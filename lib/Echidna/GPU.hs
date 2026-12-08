{-# LANGUAGE ForeignFunctionInterface #-}

-- | Experimental: run batches of fuzzing sequences on the GPU through
-- libgpuevm, for one contract whose shader was generated ahead of time.
-- Off unless ECHIDNA_GPU_LIB and ECHIDNA_GPU_SPV are set. The library is
-- loaded at run time, so builds without it are unaffected.
module Echidna.GPU
  ( Gpu(..)
  , SeqSummary(..)
  , gpuFromEnv
  , openMask
  , runGpuBatch
  ) where

import Control.Monad (forM, forM_, unless, when)
import Data.BinaryWord (unsignedWord)
import Data.Bits (complement, shiftL, shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base16 qualified as BS16
import Data.ByteString.Char8 qualified as BS8
import Data.ByteString.Unsafe (unsafeIndex)
import Data.DoubleWord (Word256, hiWord, loWord)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Map qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector qualified as V
import Data.Vector.Unboxed.Mutable qualified as MV
import Data.Word (Word32, Word64)
import Foreign.C.String (CString, peekCString, withCString)
import Foreign.C.Types (CInt(..))
import Foreign.Ptr (FunPtr, Ptr, nullFunPtr, nullPtr)
import Foreign.Storable (peekElemOff, pokeElemOff)
import System.Environment (lookupEnv)
import Text.Read (readMaybe)

import EVM.ABI (AbiValue(..), abiValueType)
import EVM.Types hiding (Env, Frame(state), Gas)

import Echidna.ABI (SelectorCache, abiCalldataCached)
import Echidna.Types.Signature (SolCall)
import Echidna.Types.Test (EchidnaTest(..), TestType(..), isOpen)
import Echidna.Types.Tx (Tx(..), TxCall(..), maxGasPerBlock)

foreign import ccall unsafe "dlopen" c_dlopen :: CString -> CInt -> IO (Ptr ())
foreign import ccall unsafe "dlsym" c_dlsym :: Ptr () -> CString -> IO (FunPtr a)
foreign import ccall unsafe "dlerror" c_dlerror :: IO CString

type OpenFn = CString -> Word32 -> IO (Ptr ())
type BufFn = Ptr () -> Word32 -> IO (Ptr Word32)
type SubmitFn = Ptr () -> Word32 -> Word32 -> Word32 -> IO CInt
type WaitFn = Ptr () -> IO CInt
type RunFn = Ptr () -> Word32 -> Word32 -> IO CInt

-- Opening compiles the pipeline and waiting blocks on the GPU: both are safe
-- calls, so other Haskell threads keep running meanwhile.
foreign import ccall safe "dynamic" mkOpen :: FunPtr OpenFn -> OpenFn
foreign import ccall unsafe "dynamic" mkBuf :: FunPtr BufFn -> BufFn
foreign import ccall unsafe "dynamic" mkSubmit :: FunPtr SubmitFn -> SubmitFn
foreign import ccall safe "dynamic" mkWait :: FunPtr WaitFn -> WaitFn
foreign import ccall safe "dynamic" mkRun :: FunPtr RunFn -> RunFn

data Gpu = Gpu
  { ctx :: Ptr ()
  , submit :: SubmitFn
  , wait :: WaitFn
  , run :: RunFn
  , ins :: V.Vector (Ptr Word32)
  , outs :: V.Vector (Ptr Word32)
  , batch :: Int
    -- ^ sequences per batch
  , target :: Addr
    -- ^ the contract the shader was generated from
  , properties :: [(Text, Int)]
    -- ^ property name and its bit in the shader's failed-properties word
  , seen :: IORef Word64
    -- ^ basic blocks this worker has covered on the GPU so far
  , seenEnds :: MV.IOVector Word64
    -- ^ (end block, outcome) pairs seen so far, a 256-bit set (see 'endWords')
  }

-- | What a sequence did on the GPU.
data SeqSummary = SeqSummary
  { failed :: !Word32
    -- ^ properties that failed after some call of the sequence
  , needsCpu :: !Bool
    -- ^ a call the shader cannot run faithfully, or a block or a way of ending
    -- a call (block and outcome) not seen before
  }

inStride, outStride :: Int
inStride = 18
outStride = 24

noCall :: Word32
noCall = 0xffffffff

hFallback :: Word32
hFallback = 4

-- | How a call ended is reported as end block * 5 + outcome class (batch.comp),
-- kept per sequence as a set in 'endWords' 64-bit words (contracts up to 51 blocks).
endWords :: Int
endWords = 4

endNone :: Word32
endNone = 0xffffffff

-- | Opens the GPU backend if ECHIDNA_GPU_LIB (libgpuevm.so) and ECHIDNA_GPU_SPV
-- (the contract's batch shader) are set. ECHIDNA_GPU_CODE names a file with the
-- runtime bytecode (hex) the shader was generated from: it must match the code
-- deployed at the target, metadata aside. ECHIDNA_GPU_BATCH sets the sequences
-- per batch, ECHIDNA_GPU_PROPS the property names in the shader's order.
gpuFromEnv :: Addr -> Maybe ByteString -> IO (Maybe Gpu)
gpuFromEnv target deployed = do
  libPath <- lookupEnv "ECHIDNA_GPU_LIB"
  spvPath <- lookupEnv "ECHIDNA_GPU_SPV"
  case (libPath, spvPath) of
    (Just lib, Just spv) -> Just <$> open lib spv
    _ -> pure Nothing
  where
  open lib spv = do
    codePath <- lookupEnv "ECHIDNA_GPU_CODE" >>= maybe (fail "ECHIDNA_GPU_CODE not set") pure
    expected <- BS16.decodeLenient . BS8.filter (`BS8.elem` "0123456789abcdefABCDEF") <$> BS.readFile codePath
    unless (fmap stripMetadata deployed == Just (stripMetadata expected)) $
      fail "GPU: the deployed code is not the code the shader was generated from"
    batch <- maybe 2048 (max 1) . (>>= readMaybe) <$> lookupEnv "ECHIDNA_GPU_BATCH"
    props <- maybe defaultProps (T.splitOn "," . T.pack) <$> lookupEnv "ECHIDNA_GPU_PROPS"
    handle <- withCString lib $ \p -> c_dlopen p 2 -- RTLD_NOW
    when (handle == nullPtr) $ c_dlerror >>= peekCString >>= fail . ("GPU: " <>)
    let sym :: String -> IO (FunPtr a)
        sym name = do
          f <- withCString name (c_dlsym handle)
          when (f == nullFunPtr) $ fail ("GPU: missing symbol " <> name)
          pure f
    openFn <- mkOpen <$> sym "gpu_open"
    inFn <- mkBuf <$> sym "gpu_in"
    outFn <- mkBuf <$> sym "gpu_out"
    submitFn <- mkSubmit <$> sym "gpu_submit"
    waitFn <- mkWait <$> sym "gpu_wait"
    runFn <- mkRun <$> sym "gpu_run"
    c <- withCString spv $ \p -> openFn p (fromIntegral batch)
    when (c == nullPtr) $ fail "GPU: gpu_open failed"
    insV <- V.fromList <$> mapM (inFn c) [0, 1]
    outsV <- V.fromList <$> mapM (outFn c) [0, 1]
    seenRef <- newIORef 0
    seenEndsV <- MV.replicate endWords 0
    pure Gpu { ctx = c, submit = submitFn, wait = waitFn, run = runFn
             , ins = insV, outs = outsV, batch, target
             , properties = zip props [0 ..], seen = seenRef, seenEnds = seenEndsV }
  defaultProps = ["echidna_alwaystrue", "echidna_revert_always", "echidna_sometimesfalse"]

-- | Drops the CBOR metadata solc appends (its length is in the last two bytes).
stripMetadata :: ByteString -> ByteString
stripMetadata code
  | n >= 2, meta + 2 <= n = BS.take (n - meta - 2) code
  | otherwise = code
  where
    n = BS.length code
    meta = fromIntegral (BS.index code (n - 2)) * 256 + fromIntegral (BS.index code (n - 1))

-- | The shader reports, per property p, bit p when it did not return true and
-- bit 16 + p when it reverted. Like Echidna, an echidna_revert_ property fails
-- when it does not revert, any other one when it does not return true.
propertyFailures :: Gpu -> Word32 -> Word32
propertyFailures gpu bits = foldl' (.|.) 0
  [ 1 `shiftL` bit
  | (name, bit) <- gpu.properties
  , let reverted = bits .&. (1 `shiftL` (16 + bit)) /= 0
        notTrue = bits .&. (1 `shiftL` bit) /= 0
  , if "echidna_revert_" `T.isPrefixOf` name then not reverted else notTrue
  ]

-- | Bits of the shader's properties whose tests are still open.
openMask :: Gpu -> [EchidnaTest] -> Word32
openMask gpu tests = foldl' (.|.) 0
  [ 1 `shiftL` bit
  | test@EchidnaTest{testType = PropertyTest name _} <- tests
  , isOpen test
  , Just bit <- [lookup name gpu.properties]
  ]

-- | Runs a batch of sequences, all starting from the deployed state, one call
-- position per dispatch. While the GPU runs one position, the next one is encoded.
runGpuBatch :: Gpu -> SelectorCache -> V.Vector [Tx] -> IO (V.Vector SeqSummary)
runGpuBatch gpu selectors seqs = do
  let n = V.length seqs
      txs = V.map V.fromList seqs
      steps = if n == 0 then 0 else V.maximum (V.map V.length txs)
  cpu <- MV.replicate n False
  failedV <- MV.replicate n (0 :: Word32)
  covV <- MV.replicate n (0 :: Word64)
  endsV <- MV.replicate (n * endWords) (0 :: Word64)
  let check rc = unless (rc == 0) $ fail "GPU: dispatch failed"
      encode p k = forM_ [0 .. n - 1] $ \t -> do
        runnable <- encodeTx gpu selectors (gpu.ins V.! p) t (txs V.! t V.!? k)
        unless runnable $ MV.unsafeWrite cpu t True
      decode p = forM_ [0 .. n - 1] $ \t -> do
        let out = gpu.outs V.! p
            base = t * outStride
        status <- peekElemOff out base
        fp <- peekElemOff out (base + 20)
        fb <- peekElemOff out (base + 21)
        c0 <- peekElemOff out (base + 22)
        c1 <- peekElemOff out (base + 23)
        end <- peekElemOff out (base + 3)
        let e = fromIntegral end
        when (end /= endNone) $
          if e >= 64 * endWords
            then MV.unsafeWrite cpu t True
            else MV.unsafeModify endsV (.|. (1 `shiftL` (e `mod` 64))) (t * endWords + e `div` 64)
        when (status == hFallback || fb /= 0) $ MV.unsafeWrite cpu t True
        MV.unsafeModify failedV (.|. propertyFailures gpu fp) t
        MV.unsafeModify covV (.|. (fromIntegral c0 .|. (fromIntegral c1 `shiftL` 32))) t
      submitStep p = gpu.submit gpu.ctx (fromIntegral n) 1 (fromIntegral p) >>= check
  when (steps > 0) $ do
    gpu.run gpu.ctx (fromIntegral n) 0 >>= check
    encode 0 0
    submitStep (0 :: Int)
    forM_ [1 .. steps - 1] $ \k -> do
      let p = k `mod` 2
      encode p k
      gpu.wait gpu.ctx >>= check
      submitStep p
      decode (1 - p)
    gpu.wait gpu.ctx >>= check
    decode ((steps - 1) `mod` 2)
  debug <- lookupEnv "ECHIDNA_GPU_DEBUG"
  when (debug == Just "1") $ do
    let count f = length . filter id <$> mapM f [0 .. n - 1]
    encFallback <- count $ \t -> pure $ any (not . runnableTx gpu) (txs V.! t)
    anyCpu <- count (MV.unsafeRead cpu)
    let reasons = [ r | t <- [0 .. min 2 (n - 1)], tx <- V.toList (txs V.! t), not (runnableTx gpu tx), let r = show tx ]
    let staticBad = length [ () | t <- [0 .. n - 1], tx <- V.toList (txs V.! t)
                                , SolCall c <- [tx.call], not (staticMatches selectors c) ]
    putStrLn $ "gpu debug: direct encoding differences " <> show staticBad
      <> ", sequences with a call the shader cannot take " <> show encFallback
      <> ", needing cpu after run " <> show anyCpu <> "; examples: " <> show (take 3 reasons)
  seen0 <- readIORef gpu.seen
  (summaries, seen') <- foldSummaries gpu n cpu failedV covV endsV seen0
  writeIORef gpu.seen seen'
  pure summaries

foldSummaries
  :: Gpu -> Int -> MV.IOVector Bool -> MV.IOVector Word32 -> MV.IOVector Word64 -> MV.IOVector Word64
  -> Word64 -> IO (V.Vector SeqSummary, Word64)
foldSummaries gpu n cpu failedV covV endsV = go 0 []
  where
  go t acc seenSoFar
    | t >= n = pure (V.fromList (reverse acc), seenSoFar)
    | otherwise = do
        fallback <- MV.unsafeRead cpu t
        fp <- MV.unsafeRead failedV t
        cov <- MV.unsafeRead covV t
        newEnds <- fmap or . forM [0 .. endWords - 1] $ \i -> do
          ends <- MV.unsafeRead endsV (t * endWords + i)
          old <- MV.unsafeRead gpu.seenEnds i
          MV.unsafeWrite gpu.seenEnds i (old .|. ends)
          pure (ends .&. complement old /= 0)
        let new = cov .&. complement seenSoFar
        go (t + 1) (SeqSummary fp (fallback || new /= 0 || newEnds) : acc) (seenSoFar .|. cov)

-- | Whether the shader can run a transaction faithfully (see 'encodeTx').
runnableTx :: Gpu -> Tx -> Bool
runnableTx gpu tx = case tx.call of
  NoCall -> True
  SolCreate _ -> False
  _ -> tx.dst == gpu.target && tx.gas == maxGasPerBlock

-- | Writes one transaction into the In buffer; False when the shader cannot run
-- it faithfully (another target, non-default gas, creation, long calldata).
encodeTx :: Gpu -> SelectorCache -> Ptr Word32 -> Int -> Maybe Tx -> IO Bool
encodeTx gpu selectors p t = \case
  Nothing -> skip True
  Just tx -> case tx.call of
    NoCall -> skip True
    SolCreate _ -> skip False
    SolCall c
      | Just (sel, arg) <- staticCall selectors c -> direct tx sel arg
      | otherwise -> calldata tx (abiCalldataCached selectors c)
    SolCalldata bs -> calldata tx bs
  where
  base = t * inStride
  skip runnable = pokeElemOff p (base + 9) noCall >> pure runnable
  calldata tx bs
    | tx.dst /= gpu.target || tx.gas /= maxGasPerBlock || BS.length bs > 36 = skip False
    | otherwise = do
        let len = BS.length bs
            byte i = if i < len then fromIntegral (unsafeIndex bs i) else 0 :: Word32
        forM_ [0 .. 8] $ \j -> do
          let i = 4 * j
          pokeElemOff p (base + j) $
            (byte i `shiftL` 24) .|. (byte (i + 1) `shiftL` 16) .|. (byte (i + 2) `shiftL` 8) .|. byte (i + 3)
        pokeElemOff p (base + 9) (fromIntegral len)
        pokeValue tx
        pure True
  -- the same layout as 'calldata', written from the selector and argument words
  direct tx sel arg
    | tx.dst /= gpu.target || tx.gas /= maxGasPerBlock = skip False
    | otherwise = do
        pokeElemOff p base sel
        case arg of
          Just w -> pokeWords p (base + 1) w >> pokeElemOff p (base + 9) 36
          Nothing -> pokeElemOff p (base + 9) 4
        pokeValue tx
        pure True
  pokeValue tx = case tx.value of
    0 -> forM_ [0 .. 7] $ \j -> pokeElemOff p (base + 10 + j) 0
    W256 v -> do
      let (a, b, c, d) = limbs64 v
      forM_ (zip [0, 2 ..] [d, c, b, a]) $ \(j, x) -> do
        pokeElemOff p (base + 10 + j) (fromIntegral x)
        pokeElemOff p (base + 11 + j) (fromIntegral (x `shiftR` 32))

-- | Selector and argument word of a call with no argument or one static
-- argument, without building the calldata bytes; Nothing for anything else.
staticCall :: SelectorCache -> SolCall -> Maybe (Word32, Maybe Word256)
staticCall selectors (name, args) = do
  selBytes <- Map.lookup (name, map abiValueType args) selectors
  let byte i = fromIntegral (BS.index selBytes i) :: Word32
      sel = (byte 0 `shiftL` 24) .|. (byte 1 `shiftL` 16) .|. (byte 2 `shiftL` 8) .|. byte 3
  case args of
    [] -> pure (sel, Nothing)
    [v] -> (\w -> (sel, Just w)) <$> staticWord v
    _ -> Nothing
  where
  staticWord = \case
    AbiUInt _ w -> Just w
    AbiInt _ i -> Just (unsignedWord i)
    AbiBool b -> Just (if b then 1 else 0)
    AbiAddress (Addr a) -> Just (fromIntegral a)
    _ -> Nothing

-- | The four 64-bit words of a 256-bit value, most significant first.
limbs64 :: Word256 -> (Word64, Word64, Word64, Word64)
limbs64 w = (hiWord (hiWord w), loWord (hiWord w), hiWord (loWord w), loWord (loWord w))

-- | A 256-bit value as 8 big-endian 32-bit words.
pokeWords :: Ptr Word32 -> Int -> Word256 -> IO ()
pokeWords p off w = do
  let (a, b, c, d) = limbs64 w
  forM_ (zip [0, 2 ..] [a, b, c, d]) $ \(j, x) -> do
    pokeElemOff p (off + j) (fromIntegral (x `shiftR` 32))
    pokeElemOff p (off + j + 1) (fromIntegral x)

-- | For ECHIDNA_GPU_DEBUG: whether 'staticCall' gives the bytes 'abiCalldataCached' gives.
staticMatches :: SelectorCache -> SolCall -> Bool
staticMatches selectors c = case staticCall selectors c of
  Nothing -> True
  Just (sel, arg) ->
    let be32 x = BS.pack [fromIntegral (x `shiftR` k) | k <- [24, 16, 8, 0 :: Int]]
        be64 x = be32 (fromIntegral (x `shiftR` 32) :: Word32) <> be32 (fromIntegral x :: Word32)
        wordBytes w = let (a, b, d, e) = limbs64 w in be64 a <> be64 b <> be64 d <> be64 e
    in be32 sel <> maybe mempty wordBytes arg == abiCalldataCached selectors c
