const vk = @import("bindings");
const support = @import("support.zig");
const check = support.check;
const create = support.create;

const Pipeline = @This();

pub const Options = struct {
    format: vk.VkFormat,
    code: []align(@alignOf(u32)) const u8,
    vertex_entry: [*:0]const u8 = "vertex",
    fragment_entry: [*:0]const u8 = "fragment",
    descriptor_layouts: []const vk.VkDescriptorSetLayout = &.{},
    push_constants: []const vk.VkPushConstantRange = &.{},
    bindings: []const vk.VkVertexInputBindingDescription = &.{},
    attributes: []const vk.VkVertexInputAttributeDescription = &.{},
    blend: enum { disabled, source_over } = .disabled,
};

device: vk.VkDevice,
handle: vk.VkPipeline,
layout: vk.VkPipelineLayout,

// Dynamic viewport/scissor, one color attachment, optional vertex/instance streams.
pub fn init(device: vk.VkDevice, options: Options) !Pipeline {
    const layout_info: vk.VkPipelineLayoutCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
        .setLayoutCount = @intCast(options.descriptor_layouts.len),
        .pSetLayouts = if (options.descriptor_layouts.len != 0) options.descriptor_layouts.ptr else null,
        .pushConstantRangeCount = @intCast(options.push_constants.len),
        .pPushConstantRanges = if (options.push_constants.len != 0) options.push_constants.ptr else null,
    };
    const layout = try create(vk.VkPipelineLayout, vk.vkCreatePipelineLayout, .{ device, &layout_info, null }, "vkCreatePipelineLayout");
    errdefer vk.vkDestroyPipelineLayout(device, layout, null);

    const shader_info = vk.VkShaderModuleCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        .codeSize = options.code.len,
        .pCode = @ptrCast(options.code.ptr),
    };
    const shader = try create(vk.VkShaderModule, vk.vkCreateShaderModule, .{ device, &shader_info, null }, "vkCreateShaderModule");
    defer vk.vkDestroyShaderModule(device, shader, null);

    const stages = [_]vk.VkPipelineShaderStageCreateInfo{
        .{
            .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
            .stage = vk.VK_SHADER_STAGE_VERTEX_BIT,
            .module = shader,
            .pName = options.vertex_entry,
        },
        .{
            .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
            .stage = vk.VK_SHADER_STAGE_FRAGMENT_BIT,
            .module = shader,
            .pName = options.fragment_entry,
        },
    };
    const vertex_input = vk.VkPipelineVertexInputStateCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
        .vertexBindingDescriptionCount = @intCast(options.bindings.len),
        .pVertexBindingDescriptions = if (options.bindings.len == 0) null else options.bindings.ptr,
        .vertexAttributeDescriptionCount = @intCast(options.attributes.len),
        .pVertexAttributeDescriptions = if (options.attributes.len == 0) null else options.attributes.ptr,
    };
    const assembly = vk.VkPipelineInputAssemblyStateCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
        .topology = vk.VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
    };
    const viewport = vk.VkPipelineViewportStateCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
        .viewportCount = 1,
        .scissorCount = 1,
    };
    const raster = vk.VkPipelineRasterizationStateCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
        .polygonMode = vk.VK_POLYGON_MODE_FILL,
        .cullMode = vk.VK_CULL_MODE_NONE,
        .frontFace = vk.VK_FRONT_FACE_COUNTER_CLOCKWISE,
        .lineWidth = 1.0,
    };
    const multisample = vk.VkPipelineMultisampleStateCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
        .rasterizationSamples = vk.VK_SAMPLE_COUNT_1_BIT,
    };
    const color_write = vk.VkPipelineColorBlendAttachmentState{
        .blendEnable = if (options.blend == .source_over) vk.VK_TRUE else vk.VK_FALSE,
        .srcColorBlendFactor = vk.VK_BLEND_FACTOR_SRC_ALPHA,
        .dstColorBlendFactor = vk.VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
        .colorBlendOp = vk.VK_BLEND_OP_ADD,
        .srcAlphaBlendFactor = vk.VK_BLEND_FACTOR_ONE,
        .dstAlphaBlendFactor = vk.VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
        .alphaBlendOp = vk.VK_BLEND_OP_ADD,
        .colorWriteMask = vk.VK_COLOR_COMPONENT_R_BIT | vk.VK_COLOR_COMPONENT_G_BIT | vk.VK_COLOR_COMPONENT_B_BIT | vk.VK_COLOR_COMPONENT_A_BIT,
    };
    const blend = vk.VkPipelineColorBlendStateCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        .attachmentCount = 1,
        .pAttachments = &color_write,
    };
    const dynamic_states = [_]vk.VkDynamicState{ vk.VK_DYNAMIC_STATE_VIEWPORT, vk.VK_DYNAMIC_STATE_SCISSOR };
    const dynamic = vk.VkPipelineDynamicStateCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
        .dynamicStateCount = dynamic_states.len,
        .pDynamicStates = &dynamic_states,
    };
    const rendering = vk.VkPipelineRenderingCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
        .colorAttachmentCount = 1,
        .pColorAttachmentFormats = &options.format,
    };
    const info = vk.VkGraphicsPipelineCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
        .pNext = &rendering,
        .stageCount = stages.len,
        .pStages = &stages,
        .pVertexInputState = &vertex_input,
        .pInputAssemblyState = &assembly,
        .pViewportState = &viewport,
        .pRasterizationState = &raster,
        .pMultisampleState = &multisample,
        .pColorBlendState = &blend,
        .pDynamicState = &dynamic,
        .layout = layout,
    };
    var pipeline: vk.VkPipeline = null;
    errdefer vk.vkDestroyPipeline(device, pipeline, null);
    try check(vk.vkCreateGraphicsPipelines(device, null, 1, &info, null, &pipeline), "vkCreateGraphicsPipelines");
    return .{ .device = device, .handle = pipeline, .layout = layout };
}

pub fn deinit(self: Pipeline) void {
    vk.vkDestroyPipeline(self.device, self.handle, null);
    vk.vkDestroyPipelineLayout(self.device, self.layout, null);
}
