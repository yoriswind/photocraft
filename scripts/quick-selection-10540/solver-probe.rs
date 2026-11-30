
#[test]
fn matched_quick_selection_solver_probe() {
    use crate::segment::SurfaceSampler;
    use photocraft_color::PixelFormat;
    use photocraft_raster::Surface;
    use std::time::Instant;

    let output = std::path::PathBuf::from(std::env::var_os("QUICK_SELECTION_PROBE_OUTPUT").unwrap());
    let canvas = Rect::new(0, 0, 6000, 4000);
    let run = |case: &str, layer: &Surface, points: &[(f32, f32)], size: f32| {
        let sampler = SurfaceSampler(layer);
        let start = Instant::now();
        let result = quick_select(&sampler, canvas, points, size).unwrap();
        let elapsed = start.elapsed();
        assert!(result.mask.iter().any(|&coverage| coverage != 0));
        let mut bytes = Vec::with_capacity(16 + result.mask.len());
        for coordinate in [result.bbox.x0, result.bbox.y0, result.bbox.x1, result.bbox.y1] {
            bytes.extend_from_slice(&coordinate.to_le_bytes());
        }
        bytes.extend_from_slice(&result.mask);
        std::fs::write(output.join(format!("{case}.mask")), bytes).unwrap();
        println!("quick10540_solver {case} elapsed_ns={}", elapsed.as_nanos());
    };

    let mut flat = Surface::new(PixelFormat::RGBA8);
    flat.fill_rect(Rect::new(0, 0, 3000, 4000), &[0.85, 0.55, 0.25, 1.0]);
    flat.fill_rect(Rect::new(3000, 0, 6000, 4000), &[0.15, 0.35, 0.75, 1.0]);
    run("matched_flat_24mp", &flat, &[(4500.0, 2000.0), (4875.0, 2000.0)], 30.0);
    drop(flat);

    let mut contrast = Surface::with_default(PixelFormat::RGBA8, &[0.0, 0.0, 0.0, 1.0]);
    contrast.fill_rect(Rect::new(2984, 1984, 3016, 2016), &[1.0, 1.0, 1.0, 1.0]);
    run("contrast_click_24mp", &contrast, &[(3000.0, 2000.0)], 6.0);
}
