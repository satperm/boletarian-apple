//! The corner of a larger image copied into a smaller one over the same memory: the title renders
//! into the corner of a large target and samples that corner through a T# of the small size (the
//! environment cube's faces at 64x64 in the lit scene's 1280x720 memory); on the GPU the two share
//! memory (the corner lies in the large image's first swizzle block, laid out as the small one's),
//! here they are images of their own.

use super::images::NImage;
use super::defer::Cmds;
use super::Exec;
use ash::vk;

impl Exec {
    /// Texels [0, `w`) x [0, `h`) of level 0, layer 0 of `src` copied into `dst` (the same format).
    pub fn copy_corner(&mut self, src: &NImage, dst: &NImage, w: u32, h: u32) -> Result<(), String> {
        self.gfx_for(src.aspect | dst.aspect)?;
        self.make_resident(dst)?;
        self.need_full();
        let cb = self.cb()?;
        let sub = vk::ImageSubresourceLayers { aspect_mask: src.aspect, mip_level: 0, base_array_layer: 0, layer_count: 1 };
        let w = w.min(src.desc.width).min(dst.desc.width).max(1);
        let h = h.min(src.desc.height).min(dst.desc.height).max(1);
        let r = [vk::ImageCopy::default().src_subresource(sub).dst_subresource(sub).extent(vk::Extent3D { width: w, height: h, depth: 1 })];
        unsafe { self.rc.cmd_copy_image(cb, src.image, vk::ImageLayout::GENERAL, dst.image, vk::ImageLayout::GENERAL, &r) };
        self.need_full();
        self.stats.copies += 1;
        Ok(())
    }
}
