
/// Matched performance fixture for the maintainer's original Low Quality Preview endpoint.
#[test]
#[ignore = "run in a paired release performance comparison"]
fn quick_selection_low_preview_24mp_timing() {
    let mut app = app_sized(6000, 4000);
    open(&mut app).unwrap();
    ui(&mut app, json!({"highQuality": false}));
    frames(&mut app, 2);
    let warm = ui(&mut app, json!({"waitPreview": true}));
    assert_eq!(warm["proxyScale"], 4);
    assert_eq!(warm["selectedProxyPixels"], 25);
    assert_eq!(warm["previewReady"], true);

    let stroke = json!({"stroke": {"points": [[4500.0, 2000.0], [4875.0, 2000.0]]}});
    let start = std::time::Instant::now();
    ui(&mut app, stroke);
    frames(&mut app, 1);
    let preview = ui(&mut app, json!({"waitPreview": true}));
    let elapsed = start.elapsed();
    assert_eq!(preview["proxyScale"], 4);
    assert_eq!(preview["previewReady"], true);
    assert_eq!(cached_edits(&app), Some(1));
    let pixels = preview["selectedProxyPixels"].as_u64().unwrap();
    assert!(pixels > 25);
    println!("quick10540 elapsed_ns={} pixels={pixels}", elapsed.as_nanos());
}
