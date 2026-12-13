const std = @import("std");
const Programs = @import("programs.build.zig").Programs;
const ConvertedAssets = @import("assets.build.zig").ConvertedAssets;

const image_name = "lazyos.img";

pub const Image = struct {
    path: std.Build.LazyPath,
    step: *std.Build.Step,
};

pub fn make(b: *std.Build, kernel: *std.Build.Step.Compile, programs: Programs, converted: ConvertedAssets, vdi: bool, preserve_uuid: bool) Image {
    const img_root = "root";

    const files = b.addWriteFiles();
    files.step.dependOn(converted.step); // staging dir must exist before copy
    files.step.dependOn(programs.step);
    _ = files.addCopyDirectory(b.path(img_root), "", .{});
    _ = files.addCopyDirectory(b.path("zig-out/ui"), "ui", .{}); // TGAs go in /ui
    _ = files.addCopyDirectory(programs.dir, "bin", .{});
    _ = files.addCopyDirectory(programs.libs_dir, "lib", .{});

    // make a bootable fat image
    const make_boot = b.addSystemCommand(&.{"scripts/make_boot.sh"});
    make_boot.addFileArg(kernel.getEmittedBin());
    const boot_fat = make_boot.addOutputFileArg("boot.fat");
    make_boot.step.dependOn(&kernel.step);

    // make a root ext2
    const make_root = b.addSystemCommand(&.{"scripts/make_root.sh"});
    make_root.addDirectoryArg(files.getDirectory());
    const root_ext2 = make_root.addOutputFileArg("root.ext2");
    make_root.step.dependOn(&files.step);

    const make_img = b.addSystemCommand(&.{"scripts/make_img.sh"});
    make_img.addFileArg(boot_fat);
    make_img.addFileArg(root_ext2);
    const img_out = make_img.addOutputFileArg("lazyos.img");
    make_img.addArg("64"); // 64MB

    // install the tracked output file
    const install_img = b.addInstallFileWithDir(img_out, .bin, image_name);
    install_img.step.dependOn(&make_img.step);

    const install_kernel = b.addInstallArtifact(kernel, .{});
    install_img.step.dependOn(&install_kernel.step);

    const step = b.step("make-image", "Build the raw disk image (also VDI with -Dvdi=true)");
    b.getInstallStep().dependOn(step);
    step.dependOn(&install_img.step);
    if (vdi) {
        const make_vdi = if (preserve_uuid) b.addSystemCommand(&.{"python3"}) else b.addSystemCommand(&.{ "qemu-img", "convert", "-f", "raw", "-O", "vdi" });
        if (preserve_uuid) {
            make_vdi.addFileArg(b.path("scripts/make_vdi.py"));
            // Read the currently installed identity on every build, including cache hits.
            make_vdi.has_side_effects = true;
        }
        make_vdi.addFileArg(img_out);
        const vdi_out = make_vdi.addOutputFileArg("lazyos.vdi");
        if (preserve_uuid) make_vdi.addDirectoryArg(b.graph.path(.install_bin, ""));
        const install_vdi = b.addInstallFileWithDir(vdi_out, .bin, "lazyos.vdi");
        step.dependOn(&install_vdi.step);
    }

    return Image{ .path = img_out, .step = step };
}
