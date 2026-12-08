{-# LANGUAGE GADTs #-}
{-# LANGUAGE DataKinds #-}

module Echidna.Worker.Fuzz (runFuzzWorker) where

import Control.Concurrent.STM (atomically, dupTChan)
import Control.Exception (evaluate)
import Control.Monad (forM, forM_, replicateM, void)
import Control.Monad.Catch (MonadThrow)
import Control.Monad.Random.Strict (MonadRandom, evalRandT, getRandom)
import Control.Monad.Reader (MonadReader, ask, asks, liftIO)
import Control.Monad.State.Strict (MonadIO, MonadState, StateT, gets, modify', runStateT)
import Control.Monad.Trans (lift)
import Data.Bits ((.&.))
import Data.IORef (atomicModifyIORef', readIORef)
import Data.List.NonEmpty qualified as NE
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Vector qualified as V
import GHC.Clock (getMonotonicTime)
import System.IO (hPutStrLn, stderr)
import System.Random (mkStdGen)

import EVM.Types hiding (Env, Frame(state), Gas)

import Echidna.ABI
import Echidna.GPU (Gpu(..), SeqSummary(..), gpuFromEnv, openMask, runGpuBatch)
import Echidna.Mutator.Corpus
import Echidna.Orphans.Rand ()
import Echidna.Shrink (isShrinkable, shrinkWorkerTests)
import Echidna.Transaction
import Echidna.Types.Campaign
import Echidna.Types.Config
import Echidna.Types.Random (rElem)
import Echidna.Types.Solidity (SolConf(..))
import Echidna.Types.Test
import Echidna.Types.Test qualified as Test
import Echidna.Types.Tx (Tx)
import Echidna.Types.Worker
import Echidna.Worker.Command (checkMessages)
import Echidna.Worker.Sequence (callseq, replayCorpus)

-- | Run a fuzzing campaign given an initial universe state, some tests, and an
-- optional dictionary to generate calls with. Return the 'Campaign' state once
-- we can't solve or shrink anything.
runFuzzWorker
  :: (MonadIO m, MonadThrow m, MonadReader Env m)
  => StateT WorkerState m ()
  -- ^ Callback to run after each state update (for instrumentation)
  -> StateT WorkerState m ()
  -- ^ Callback to run once the worker is ready for external commands
  -> VM Concrete -- ^ Initial VM state
  -> GenDict -- ^ Generation dictionary
  -> Int     -- ^ Worker id starting from 0
  -> [(FilePath, [Tx])]
  -- ^ Initial corpus of transactions
  -> Int     -- ^ Test limit for this worker
  -> m (WorkerStopReason, WorkerState)
runFuzzWorker callback onReady vm dict workerId initialCorpus testLimit = do
  bus <- asks (.bus)
  let
    effectiveSeed = dict.defSeed + workerId
    initialState =
      initialWorkerState { workerId
                         , genDict = dict { defSeed = effectiveSeed }
                         }

  solConf <- asks (.cfg.solConf)
  let deployed = case Map.lookup (LitAddr solConf.contractAddr) vm.env.contracts of
        Just Contract{code = RuntimeCode (ConcreteRuntimeCode bs)} -> Just bs
        _ -> Nothing
  gpu <- liftIO $ gpuFromEnv solConf.contractAddr deployed

  flip runStateT initialState $ do
    flip evalRandT (mkStdGen effectiveSeed) $ do
      lift callback
      void $ replayCorpus vm initialCorpus
      -- Each worker reads the bus through its own duplicate, so a message
      -- reaches every worker instead of being raced for by whoever gets there
      -- first.
      chan <- liftIO $ atomically $ dupTChan bus
      lift onReady
      run gpu chan

  where
  run gpu chan = do
    checkMessages vm chan
    testRefs <- asks (.testRefs)
    tests <- liftIO $ traverse readIORef testRefs
    CampaignConf{stopOnFail, shrinkLimit} <- asks (.cfg.campaignConf)
    ncalls <- gets (.ncalls)

    let
      closeOptimizationTest test =
        case test.testType of
          OptimizationTest _ _ ->
            test { Test.state = Large 0
                 , workerId = Just workerId
                 }
          _ -> test

    if | stopOnFail && any isConclusiveFailure tests ->
         lift callback >> pure FastFailed

       -- we shrink first before going back to fuzzing
       | any (isShrinkable shrinkLimit workerId) tests ->
         shrink >> lift callback >> run gpu chan

       -- no shrinking work, fuzz
       | (null tests || any isOpen tests) && ncalls < testLimit ->
         fuzz gpu >> lift callback >> run gpu chan

       -- Test limit reached. Close any open optimization tests so they
       -- enter the shrink loop above, same as other test types.
       | ncalls >= testLimit && any (\t -> isOpen t && isOptimizationTest t) tests -> do
         liftIO $ forM_ testRefs $ \testRef ->
            atomicModifyIORef' testRef (\test -> (closeOptimizationTest test, ()))
         lift callback >> run gpu chan

       -- no more work to do, exit
       | otherwise ->
         lift callback >> pure TestLimitReached

  fuzz gpu = case gpu of
    Nothing -> randseq vm.env.contracts >>= \txs -> fst <$> callseq vm txs False
    Just g -> vm <$ fuzzOnGpu g

  -- Experimental: generate a batch of sequences and run it on the GPU. Only the
  -- sequences that falsify an open property, reach a block not covered before,
  -- or contain a call the GPU cannot run are executed again by hevm, which
  -- updates tests, coverage and corpus as usual. The rest only count as calls.
  fuzzOnGpu g = do
    t0 <- liftIO getMonotonicTime
    seqs <- V.replicateM g.batch (randseq vm.env.contracts)
    _ <- liftIO $ evaluate (V.foldl' (\acc txs -> acc + length txs) 0 seqs)
    t1 <- liftIO getMonotonicTime
    selectors <- asks (.functionSelectors)
    summaries <- liftIO $ runGpuBatch g selectors seqs
    t2 <- liftIO getMonotonicTime
    testRefs <- asks (.testRefs)
    replays <- fmap sum . forM (V.toList (V.zip seqs summaries)) $ \(txs, summary) -> do
      tests <- liftIO $ traverse readIORef testRefs
      if summary.needsCpu || summary.failed .&. openMask g tests /= 0
        then 1 <$ callseq vm txs False
        else 0 <$ modify' (\workerState -> workerState { ncalls = workerState.ncalls + length txs })
    t3 <- liftIO getMonotonicTime
    liftIO $ hPutStrLn stderr $ "gpu batch: generate " <> show (t1 - t0) <> " s, gpu " <> show (t2 - t1)
      <> " s, replay " <> show (t3 - t2) <> " s (" <> show (replays :: Int) <> " sequences)"

  -- TODO: Shrinking only this worker's tests makes some workers run longer as
  -- they work less on their test limit portion during shrinking. We should move
  -- to a test limit shared between workers to avoid that. This way other
  -- workers will "drain" the work queue.
  shrink = shrinkWorkerTests workerId vm

-- | Generate a new sequence of transactions: from one of the sequences
-- prioritized over the bus, or, failing that, the standard way.
randseq
  :: (MonadRandom m, MonadReader Env m, MonadState WorkerState m, MonadIO m)
  => Map (Expr 'EAddr) Contract
  -> m [Tx]
randseq deployedContracts = do
  prioritized <- gets (.prioritizedSequences)
  case NE.nonEmpty prioritized of
    Nothing -> genStandardSeq deployedContracts
    Just seqs -> do
      -- Pick one of the prioritized sequences, then use it only with the
      -- probability it was injected with.
      (prob, prototypes) <- rElem seqs
      roll <- getRandom
      if roll <= prob
        then genPrioritizedSeq deployedContracts prototypes
        else genStandardSeq deployedContracts

-- | Generate a new sequence of transactions, either using the corpus or with
-- randomly created transactions
genStandardSeq
  :: (MonadRandom m, MonadReader Env m, MonadState WorkerState m, MonadIO m)
  => Map (Expr 'EAddr) Contract
  -> m [Tx]
genStandardSeq deployedContracts = do
  env <- ask
  let world = env.world

  let
    mutConsts = env.cfg.campaignConf.mutConsts
    seqLen = env.cfg.campaignConf.seqLen

  -- TODO: include reproducer when optimizing
  --let rs = filter (not . null) $ map (.testReproducer) $ ca._tests

  -- Generate new random transactions
  randTxs <- replicateM seqLen (genTx world deployedContracts)
  -- Generate a random mutator
  cmut <- if seqLen == 1 then seqMutatorsStateless (fromConsts mutConsts)
                         else seqMutatorsStateful (fromConsts mutConsts)
  -- Fetch the mutator
  let mut = getCorpusMutation cmut
  corpus <- liftIO $ readIORef env.corpusRef
  if null corpus
    then pure randTxs -- Use the generated random transactions
    else mut seqLen corpus randTxs -- Apply the mutator
