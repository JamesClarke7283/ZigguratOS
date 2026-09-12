const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .abi = .none,
        .cpu_model = .baseline,
        .cpu_features_sub = std.Target.x86.featureSet(&.{ .mmx, .sse, .sse2, .avx, .avx2 }),
        .cpu_features_add = std.Target.x86.featureSet(&.{.soft_float}),
    });
    const kernel = b.addExecutable(.{
        .name = "kernel64.elf",
        .use_llvm = true,
        .use_lld = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel.zig"),
            .target = target,
            .optimize = b.option(std.builtin.OptimizeMode, "optimize", "Kernel optimization mode") orelse .ReleaseSafe,
            .red_zone = false,
            .stack_protector = false,
            .stack_check = false,
            .code_model = .small,
            .pic = false,
        }),
    });
    kernel.entry = .{ .symbol_name = "_start" };
    kernel.setLinkerScript(b.path("src/arch/x86_64/linker.ld"));
    kernel.root_module.addAssemblyFile(b.path("src/arch/x86_64/boot.S"));
    kernel.root_module.addAssemblyFile(b.path("src/arch/x86_64/interrupts.S"));
    b.installArtifact(kernel);
}
