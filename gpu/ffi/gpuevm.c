// gpuevm.h implementation (Vulkan). Buffers: 0 In, 1 Out, 2 Cov, 4 State, and
// the second pair 5 In, 6 Out, are host-visible and stay mapped; 3 Scratch
// (stack, memory, storage) is device-local. Descriptor set p binds In/Out pair p.
#include "gpuevm.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

#define CHECK(call) do { VkResult r_ = (call); if (r_ != VK_SUCCESS) { \
    fprintf(stderr, "gpuevm: %s failed: %d (line %d)\n", #call, r_, __LINE__); goto fail; } } while (0)

// evm.glsl SCRATCH_WORDS plus the entry count batch.comp keeps after it.
#define SCRATCH_WORDS (32u * 8u + 512u / 4u + 8u * 25u + 8u * 8u + 1u)
#define NBUFS 7
#define NBINDS 5

typedef struct { VkBuffer buffer; VkDeviceMemory memory; void *map; } Buf;

struct gpu_ctx {
    VkInstance instance;
    VkDevice device;
    VkQueue queue;
    Buf bufs[NBUFS];
    VkShaderModule shader;
    VkDescriptorSetLayout dsl;
    VkPipelineLayout layout;
    VkPipeline pipeline;
    VkDescriptorPool pool;
    VkDescriptorSet sets[2];
    VkCommandPool cmdpool;
    VkCommandBuffer cmd;
    VkFence fence;
    uint32_t max_n, n;
    char name[VK_MAX_PHYSICAL_DEVICE_NAME_SIZE];
};

static void *read_file(const char *path, size_t *size) {
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); return NULL; }
    fseek(f, 0, SEEK_END); *size = (size_t)ftell(f); fseek(f, 0, SEEK_SET);
    void *buf = malloc(*size);
    if (fread(buf, 1, *size, f) != *size) { perror(path); fclose(f); free(buf); return NULL; }
    fclose(f);
    return buf;
}

// First memory type with all of `want`, preferring one that also has `nice`.
static uint32_t pick_memory(VkPhysicalDevice gpu, uint32_t bits, VkMemoryPropertyFlags want, VkMemoryPropertyFlags nice) {
    VkPhysicalDeviceMemoryProperties mp; vkGetPhysicalDeviceMemoryProperties(gpu, &mp);
    uint32_t found = UINT32_MAX;
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
        VkMemoryPropertyFlags f = mp.memoryTypes[i].propertyFlags;
        if (!(bits & (1u << i)) || (f & want) != want) continue;
        if ((f & nice) == nice) return i;
        if (found == UINT32_MAX) found = i;
    }
    return found;
}

static int make_buffer(gpu_ctx *c, VkPhysicalDevice gpu, Buf *b, VkDeviceSize size,
                       VkMemoryPropertyFlags want, VkMemoryPropertyFlags nice) {
    VkBufferCreateInfo bci = { .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = size,
                               .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
                               .sharingMode = VK_SHARING_MODE_EXCLUSIVE };
    CHECK(vkCreateBuffer(c->device, &bci, NULL, &b->buffer));
    VkMemoryRequirements req; vkGetBufferMemoryRequirements(c->device, b->buffer, &req);
    uint32_t mt = pick_memory(gpu, req.memoryTypeBits, want, nice);
    if (mt == UINT32_MAX) { fprintf(stderr, "gpuevm: no suitable memory type\n"); return -1; }
    VkMemoryAllocateInfo mai = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                 .allocationSize = req.size, .memoryTypeIndex = mt };
    CHECK(vkAllocateMemory(c->device, &mai, NULL, &b->memory));
    CHECK(vkBindBufferMemory(c->device, b->buffer, b->memory, 0));
    if (want & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) {
        CHECK(vkMapMemory(c->device, b->memory, 0, VK_WHOLE_SIZE, 0, &b->map));
        memset(b->map, 0, size);
    }
    return 0;
fail:
    return -1;
}

gpu_ctx *gpu_open(const char *spv_path, uint32_t max_n) {
    gpu_ctx *c = calloc(1, sizeof *c);
    size_t spv_size;
    uint32_t *spv = read_file(spv_path, &spv_size);
    if (!c || !spv) goto fail;
    c->max_n = max_n;

    VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
    VkInstanceCreateInfo ici = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
    CHECK(vkCreateInstance(&ici, NULL, &c->instance));

    uint32_t ndev = 0; CHECK(vkEnumeratePhysicalDevices(c->instance, &ndev, NULL));
    VkPhysicalDevice devs[8]; if (ndev > 8) ndev = 8;
    if (ndev == 0) { fprintf(stderr, "gpuevm: no Vulkan device\n"); goto fail; }
    CHECK(vkEnumeratePhysicalDevices(c->instance, &ndev, devs));
    VkPhysicalDevice gpu = devs[0];
    for (uint32_t i = 0; i < ndev; i++) {
        VkPhysicalDeviceProperties p; vkGetPhysicalDeviceProperties(devs[i], &p);
        if (p.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU) { gpu = devs[i]; break; }
    }
    VkPhysicalDeviceProperties props; vkGetPhysicalDeviceProperties(gpu, &props);
    memcpy(c->name, props.deviceName, sizeof c->name);

    uint32_t nq = 0; vkGetPhysicalDeviceQueueFamilyProperties(gpu, &nq, NULL);
    VkQueueFamilyProperties qf[16]; if (nq > 16) nq = 16;
    vkGetPhysicalDeviceQueueFamilyProperties(gpu, &nq, qf);
    uint32_t family = UINT32_MAX;
    for (uint32_t i = 0; i < nq; i++) if (qf[i].queueFlags & VK_QUEUE_COMPUTE_BIT) { family = i; break; }
    if (family == UINT32_MAX) { fprintf(stderr, "gpuevm: no compute queue\n"); goto fail; }

    float prio = 1.0f;
    VkDeviceQueueCreateInfo qci = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
                                    .queueFamilyIndex = family, .queueCount = 1, .pQueuePriorities = &prio };
    VkDeviceCreateInfo dci = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci };
    CHECK(vkCreateDevice(gpu, &dci, NULL, &c->device));
    vkGetDeviceQueue(c->device, family, 0, &c->queue);

    // The CPU writes In (write-combined is fine) and reads Out/Cov/State (cached is much faster).
    const VkMemoryPropertyFlags host = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    const VkDeviceSize n = max_n;
    if (make_buffer(c, gpu, &c->bufs[0], n * GPU_IN_STRIDE * 4, host, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) ||
        make_buffer(c, gpu, &c->bufs[1], n * GPU_OUT_STRIDE * 4, host, VK_MEMORY_PROPERTY_HOST_CACHED_BIT) ||
        make_buffer(c, gpu, &c->bufs[2], GPU_COV_WORDS * 4, host, VK_MEMORY_PROPERTY_HOST_CACHED_BIT) ||
        make_buffer(c, gpu, &c->bufs[3], n * SCRATCH_WORDS * 4, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, 0) ||
        make_buffer(c, gpu, &c->bufs[4], n * GPU_STATE_STRIDE * 4, host, VK_MEMORY_PROPERTY_HOST_CACHED_BIT) ||
        make_buffer(c, gpu, &c->bufs[5], n * GPU_IN_STRIDE * 4, host, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) ||
        make_buffer(c, gpu, &c->bufs[6], n * GPU_OUT_STRIDE * 4, host, VK_MEMORY_PROPERTY_HOST_CACHED_BIT))
        goto fail;

    VkShaderModuleCreateInfo smci = { .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = spv_size, .pCode = spv };
    CHECK(vkCreateShaderModule(c->device, &smci, NULL, &c->shader));

    VkDescriptorSetLayoutBinding binds[NBINDS];
    for (uint32_t i = 0; i < NBINDS; i++)
        binds[i] = (VkDescriptorSetLayoutBinding){ .binding = i, .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                                                   .descriptorCount = 1, .stageFlags = VK_SHADER_STAGE_COMPUTE_BIT };
    VkDescriptorSetLayoutCreateInfo dslci = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
                                              .bindingCount = NBINDS, .pBindings = binds };
    CHECK(vkCreateDescriptorSetLayout(c->device, &dslci, NULL, &c->dsl));
    VkPushConstantRange pcr = { .stageFlags = VK_SHADER_STAGE_COMPUTE_BIT, .offset = 0, .size = 2 * sizeof(uint32_t) };
    VkPipelineLayoutCreateInfo plci = { .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1,
                                        .pSetLayouts = &c->dsl, .pushConstantRangeCount = 1, .pPushConstantRanges = &pcr };
    CHECK(vkCreatePipelineLayout(c->device, &plci, NULL, &c->layout));

    VkComputePipelineCreateInfo cpci = { .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO, .layout = c->layout,
        .stage = { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_COMPUTE_BIT,
                   .module = c->shader, .pName = "main" } };
    CHECK(vkCreateComputePipelines(c->device, VK_NULL_HANDLE, 1, &cpci, NULL, &c->pipeline));

    VkDescriptorPoolSize ps = { .type = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 2 * NBINDS };
    VkDescriptorPoolCreateInfo dpci = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = 2,
                                        .poolSizeCount = 1, .pPoolSizes = &ps };
    CHECK(vkCreateDescriptorPool(c->device, &dpci, NULL, &c->pool));
    VkDescriptorSetLayout dsls[2] = { c->dsl, c->dsl };
    VkDescriptorSetAllocateInfo dsai = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = c->pool,
                                         .descriptorSetCount = 2, .pSetLayouts = dsls };
    CHECK(vkAllocateDescriptorSets(c->device, &dsai, c->sets));
    VkDescriptorBufferInfo bi[2][NBINDS];
    VkWriteDescriptorSet w[2 * NBINDS];
    for (uint32_t p = 0; p < 2; p++)
        for (uint32_t i = 0; i < NBINDS; i++) {
            uint32_t b = p == 1 && i < 2 ? 5 + i : i;
            bi[p][i] = (VkDescriptorBufferInfo){ c->bufs[b].buffer, 0, VK_WHOLE_SIZE };
            w[p * NBINDS + i] = (VkWriteDescriptorSet){ .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = c->sets[p],
                                                        .dstBinding = i, .descriptorCount = 1,
                                                        .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                                                        .pBufferInfo = &bi[p][i] };
        }
    vkUpdateDescriptorSets(c->device, 2 * NBINDS, w, 0, NULL);

    VkCommandPoolCreateInfo cpoolci = { .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .queueFamilyIndex = family,
                                        .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT };
    CHECK(vkCreateCommandPool(c->device, &cpoolci, NULL, &c->cmdpool));
    VkCommandBufferAllocateInfo cbai = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = c->cmdpool,
                                         .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1 };
    CHECK(vkAllocateCommandBuffers(c->device, &cbai, &c->cmd));
    VkFenceCreateInfo fci = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
    CHECK(vkCreateFence(c->device, &fci, NULL, &c->fence));
    free(spv);
    return c;
fail:
    free(spv);
    gpu_close(c);
    return NULL;
}

int gpu_submit(gpu_ctx *c, uint32_t n, uint32_t mode, uint32_t parity) {
    if (parity > 1) { fprintf(stderr, "gpuevm: parity %u\n", parity); return -1; }
    if (n == 0 || n > c->max_n) { fprintf(stderr, "gpuevm: n = %u outside 1..%u\n", n, c->max_n); return -1; }
    if (mode == GPU_MODE_RESET) c->n = n;
    else if (n != c->n) { fprintf(stderr, "gpuevm: n = %u but reset with %u\n", n, c->n); return -1; }
    uint32_t pc[2] = { n, mode };
    CHECK(vkResetCommandBuffer(c->cmd, 0));
    VkCommandBufferBeginInfo cbbi = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
                                      .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT };
    CHECK(vkBeginCommandBuffer(c->cmd, &cbbi));
    vkCmdBindPipeline(c->cmd, VK_PIPELINE_BIND_POINT_COMPUTE, c->pipeline);
    vkCmdBindDescriptorSets(c->cmd, VK_PIPELINE_BIND_POINT_COMPUTE, c->layout, 0, 1, &c->sets[parity], 0, NULL);
    vkCmdPushConstants(c->cmd, c->layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof pc, pc);
    vkCmdDispatch(c->cmd, (n + 63) / 64, 1, 1);
    // Make the shader's writes visible to the host once the fence signals.
    VkMemoryBarrier mb = { .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT,
                           .dstAccessMask = VK_ACCESS_HOST_READ_BIT };
    vkCmdPipelineBarrier(c->cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &mb, 0, NULL, 0, NULL);
    CHECK(vkEndCommandBuffer(c->cmd));
    VkSubmitInfo si = { .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &c->cmd };
    CHECK(vkResetFences(c->device, 1, &c->fence));
    CHECK(vkQueueSubmit(c->queue, 1, &si, c->fence));
    return 0;
fail:
    return -1;
}

int gpu_wait(gpu_ctx *c) {
    CHECK(vkWaitForFences(c->device, 1, &c->fence, VK_TRUE, UINT64_MAX));
    return 0;
fail:
    return -1;
}

int gpu_run(gpu_ctx *c, uint32_t n, uint32_t mode) {
    return gpu_submit(c, n, mode, 0) || gpu_wait(c) ? -1 : 0;
}

uint32_t *gpu_in(gpu_ctx *c, uint32_t parity) { return c->bufs[parity ? 5 : 0].map; }
uint32_t *gpu_out(gpu_ctx *c, uint32_t parity) { return c->bufs[parity ? 6 : 1].map; }
uint32_t *gpu_cov(gpu_ctx *c) { return c->bufs[2].map; }
uint32_t *gpu_state(gpu_ctx *c) { return c->bufs[4].map; }
const char *gpu_device_name(gpu_ctx *c) { return c->name; }

void gpu_close(gpu_ctx *c) {
    if (!c) return;
    if (c->device) {
        vkDeviceWaitIdle(c->device);
        if (c->fence) vkDestroyFence(c->device, c->fence, NULL);
        if (c->cmdpool) vkDestroyCommandPool(c->device, c->cmdpool, NULL);
        if (c->pool) vkDestroyDescriptorPool(c->device, c->pool, NULL);
        if (c->pipeline) vkDestroyPipeline(c->device, c->pipeline, NULL);
        if (c->layout) vkDestroyPipelineLayout(c->device, c->layout, NULL);
        if (c->dsl) vkDestroyDescriptorSetLayout(c->device, c->dsl, NULL);
        if (c->shader) vkDestroyShaderModule(c->device, c->shader, NULL);
        for (int i = 0; i < NBUFS; i++) {
            if (c->bufs[i].buffer) vkDestroyBuffer(c->device, c->bufs[i].buffer, NULL);
            if (c->bufs[i].memory) vkFreeMemory(c->device, c->bufs[i].memory, NULL);
        }
        vkDestroyDevice(c->device, NULL);
    }
    if (c->instance) vkDestroyInstance(c->instance, NULL);
    free(c);
}
