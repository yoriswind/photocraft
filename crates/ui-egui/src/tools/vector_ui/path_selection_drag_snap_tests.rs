//! #19817: drive the Path Selection tool host on synthetic geometry from the issue's measurements.

use craft::ui::canvas::ToolHostResponse;
use craft::ui::runtime::env::{Env, UnitKind};
use egui::Modifiers;
use photocraft_doc::{LayerContent, LayerId, Path};
use photocraft_geom::Affine;
use serde_json::{Value, json};

use super::{MovedPath, path_selection_preview};
use crate::canvas::{ToolEvent, testing, tool_event_response};
use crate::state::Tool;
use crate::{PhotocraftApp, Services};

const SHAPE_CENTER: [f64; 2] = [225.0, 525.0];
const SAVED_CENTER: [f64; 2] = [200.0, 680.0];
const SAVED_PATH: &str = "Saved rectangle";

fn document(with_targets: bool) -> Box<PhotocraftApp> {
    let mut app = PhotocraftApp::new(photocraft_engine::Session::new(), Services::default());
    app.run("file.new", json!({"width": 1000, "height": 800})).unwrap();
    if with_targets {
        for (name, [x, y, width, height]) in [("A", [100, 100, 200, 160]), ("C", [400, 100, 100, 100]), ("B", [600, 400, 150, 120])] {
            app.run("layer.new.layer", json!({"name": name})).unwrap();
            app.run("select.rect", json!({"x": x, "y": y, "width": width, "height": height})).unwrap();
            app.run("edit.fill", json!({"color": "#224488"})).unwrap();
        }
        app.run("select.deselect", json!({})).unwrap();
    }
    app.sync_views();
    testing::window(&mut app, egui::vec2(1400.0, 1100.0));
    app.ui.views[0].zoom = 1.0;
    app.ui.views[0].clear_pending();
    app.ui.tool = Tool::PathSelection;
    app.ui.extras.snap = true;
    app.ui.extras.guides = true;
    app.ui.view.show.canvas_guides = true;
    app.ui.view.show.smart_guides = true;
    app.ui.view.snap_to.guides = true;
    app.ui.view.snap_to.layers = true;
    app.ui.view.snap_to.document_bounds = true;
    app
}

fn ellipse(app: &mut PhotocraftApp) -> MovedPath {
    let reply = app.run("shape.create", json!({"kind": "ellipse", "rect": [150, 450, 150, 150], "fill": "#cc6622", "useAlignedRendering": false})).unwrap();
    MovedPath::Shape(reply["layer"].as_u64().unwrap())
}

fn rectangle([x, y]: [i32; 2]) -> Value {
    json!({"closed": true, "knots": [[x, y], [x + 100, y], [x + 100, y + 80], [x, y + 80]]})
}

fn set_path(app: &mut PhotocraftApp, name: &str, subpaths: Vec<Value>) {
    app.run("path.set", json!({"name": name, "path": {"subpaths": subpaths}})).unwrap();
    app.ui.selected_path = Some(name.into());
}

fn path(app: &PhotocraftApp, target: MovedPath) -> &Path {
    let doc = &app.session.active().unwrap().doc;
    match target {
        MovedPath::Work => doc.work_path.as_ref().unwrap(),
        MovedPath::Saved => &doc.paths.iter().find(|p| p.name == SAVED_PATH).unwrap().path,
        MovedPath::Shape(id) => {
            let LayerContent::Shape(shape) = &doc.layer(LayerId(id)).unwrap().content else { panic!("expected a shape layer") };
            &shape.path
        }
    }
}

fn press(app: &mut PhotocraftApp, [x, y]: [f64; 2], mods: Modifiers) {
    tool_event_response(app, ToolEvent::Down { x, y, pressure: 1.0 }, mods);
}

fn follow(app: &mut PhotocraftApp, [x, y]: [f64; 2], mods: Modifiers) -> ToolHostResponse {
    tool_event_response(app, ToolEvent::Move { x, y, pressure: 1.0 }, mods)
}

fn release(app: &mut PhotocraftApp, [x, y]: [f64; 2], mods: Modifiers) {
    tool_event_response(app, ToolEvent::Up { x, y }, mods);
}

fn history(app: &PhotocraftApp) -> usize {
    app.session.active().unwrap().history.past_len()
}

fn assert_preview(app: &PhotocraftApp, target: MovedPath, expected: &Path, response: ToolHostResponse, [dx, dy]: [f64; 2]) {
    let shown = path_selection_preview(app, &app.session.active().unwrap().doc).expect("the drag previews a path");
    assert_eq!(shown, (target, expected.clone()));
    let units = Env::of_root(app.ctx()).units();
    let readout = response.readout.expect("the drag reports its displacement");
    assert_eq!(readout.rows[0].0.as_str(), if dx < 0.0 { "←" } else { "→" });
    assert_eq!(readout.rows[1].0.as_str(), if dy < 0.0 { "↑" } else { "↓" });
    let values = readout.rows.iter().map(|(_, value)| value.clone()).collect::<Vec<_>>();
    assert_eq!(values, [dx, dy].map(|d| units.text(UnitKind::Pixels, d.abs(), 1..=1)));
}

fn assert_drag(app: &mut PhotocraftApp, target: MovedPath, from: [f64; 2], to: [f64; 2], mods: Modifiers, [dx, dy]: [f64; 2]) {
    let original = path(app, target).clone();
    let expected = original.transform(&Affine::translate(dx, dy));
    let before = history(app);
    press(app, from, Modifiers::NONE);
    let response = follow(app, to, mods);
    assert_preview(app, target, &expected, response, [dx, dy]);
    assert_eq!(path(app, target), &original);
    assert_eq!(history(app), before, "preview makes no History step");
    release(app, to, mods);
    assert_eq!(path(app, target), &expected);
    assert_eq!(history(app), before + 1, "the release moves the path in one step");
    app.run("history.undo", json!({})).unwrap();
    assert_eq!(path(app, target), &original);
}

#[test]
fn path_drag_snaps_both_axes_to_other_layers_and_commits_what_it_shows() {
    let mut app = document(true);
    let shape = ellipse(&mut app);
    assert_drag(&mut app, shape, SHAPE_CENTER, [179.0, 525.0], Modifiers::NONE, [-50.0, -5.0]);

    set_path(&mut app, SAVED_PATH, vec![rectangle([150, 640])]);
    assert_drag(&mut app, MovedPath::Saved, SAVED_CENTER, [154.0, 680.0], Modifiers::NONE, [-50.0, 0.0]);
}

#[test]
fn path_drag_snaps_its_bounds_to_canvas_center_edge_and_guide() {
    let mut app = document(false);
    let shape = ellipse(&mut app);
    app.run("view.newGuide", json!({"orientation": "vertical", "position": 870})).unwrap();
    for (to_x, snapped_dx) in [(497.0, 275.0), (921.0, 700.0), (949.0, 720.0)] {
        assert_drag(&mut app, shape, SHAPE_CENTER, [to_x, 525.0], Modifiers::NONE, [snapped_dx, 0.0]);
    }
}

#[test]
fn path_drag_snaps_inside_the_pull_distance_and_without_smart_guides() {
    let mut app = document(true);
    let shape = ellipse(&mut app);
    app.ui.view.show.smart_guides = false;
    assert_drag(&mut app, shape, SHAPE_CENTER, [182.0, 525.0], Modifiers::NONE, [-50.0, -5.0]);
    assert_drag(&mut app, shape, SHAPE_CENTER, [183.0, 525.0], Modifiers::NONE, [-42.0, -5.0]);
}

#[test]
fn path_drag_suspends_snapping_with_control_or_view_snap_off() {
    let mut app = document(true);
    let shape = ellipse(&mut app);
    let ctrl = if cfg!(target_os = "macos") { Modifiers::CTRL } else { Modifiers::COMMAND };
    assert_drag(&mut app, shape, SHAPE_CENTER, [179.0, 525.0], ctrl, [-46.0, 0.0]);
    app.ui.extras.snap = false;
    assert_drag(&mut app, shape, SHAPE_CENTER, [179.0, 525.0], Modifiers::NONE, [-46.0, 0.0]);
}

#[test]
fn release_uses_its_current_modifiers_even_without_another_move() {
    let mut app = document(true);
    let shape = ellipse(&mut app);
    let original = path(&app, shape).clone();
    let to = [179.0, 525.0];
    let ctrl = if cfg!(target_os = "macos") { Modifiers::CTRL } else { Modifiers::COMMAND };
    press(&mut app, SHAPE_CENTER, Modifiers::NONE);
    let response = follow(&mut app, to, Modifiers::NONE);
    assert_preview(&app, shape, &original.transform(&Affine::translate(-50.0, -5.0)), response, [-50.0, -5.0]);
    release(&mut app, to, ctrl);
    assert_eq!(path(&app, shape), &original.transform(&Affine::translate(-46.0, 0.0)));
}

#[test]
fn horizontal_shift_drag_snaps_without_moving_off_its_axis() {
    let mut app = document(true);
    let shape = ellipse(&mut app);
    assert_drag(&mut app, shape, SHAPE_CENTER, [179.0, 525.0], Modifiers::SHIFT, [-50.0, 0.0]);
}

#[test]
fn dragged_shape_does_not_snap_back_to_its_own_edges() {
    let mut app = document(false);
    let shape = ellipse(&mut app);
    assert_drag(&mut app, shape, SHAPE_CENTER, [229.0, 552.0], Modifiers::NONE, [4.0, 27.0]);
}

#[test]
fn unmeasured_shapes_and_zoom_keep_their_original_drag() {
    let mut app = document(true);
    let shape = ellipse(&mut app);
    app.run("shape.edit", json!({"useAlignedRendering": true})).unwrap();
    assert_drag(&mut app, shape, SHAPE_CENTER, [179.0, 525.0], Modifiers::NONE, [-46.0, 0.0]);

    app.run("shape.edit", json!({"useAlignedRendering": false})).unwrap();
    app.ui.views[0].zoom = 1.25;
    app.ui.views[0].clear_pending();
    assert_drag(&mut app, shape, SHAPE_CENTER, [179.0, 525.0], Modifiers::NONE, [-46.0, 0.0]);

    app.ui.views[0].zoom = 1.0;
    app.ui.views[0].clear_pending();
    app.run("shape.edit", json!({"transform": [0.8, 0.6, -0.6, 0.8, 360, -30]})).unwrap();
    assert_drag(&mut app, shape, SHAPE_CENTER, [179.0, 525.0], Modifiers::NONE, [-46.0, 0.0]);
}

#[test]
fn unmeasured_paths_and_targets_keep_their_original_drag() {
    let mut app = document(true);
    set_path(&mut app, "work", vec![rectangle([150, 640])]);
    assert_drag(&mut app, MovedPath::Work, SAVED_CENTER, [154.0, 680.0], Modifiers::NONE, [-46.0, 0.0]);

    set_path(&mut app, SAVED_PATH, vec![rectangle([150, 640]), rectangle([350, 640])]);
    press(&mut app, SAVED_CENTER, Modifiers::NONE);
    release(&mut app, SAVED_CENTER, Modifiers::NONE);
    press(&mut app, [400.0, 680.0], Modifiers::SHIFT);
    release(&mut app, [400.0, 680.0], Modifiers::SHIFT);
    assert_drag(&mut app, MovedPath::Saved, SAVED_CENTER, [154.0, 680.0], Modifiers::NONE, [-46.0, 0.0]);

    set_path(&mut app, SAVED_PATH, vec![rectangle([150, 640])]);
    let a = app.session.active().unwrap().doc.walk().into_iter().find_map(|(_, _, l)| (l.name == "A").then_some(l.id)).unwrap();
    for hidden in [false, true] {
        app.session
            .edit("make the snap target unavailable", |doc, _| {
                let layer = doc.layer_mut(a).unwrap();
                layer.locks.position = !hidden;
                layer.visible = !hidden;
                Ok(())
            })
            .unwrap();
        assert_drag(&mut app, MovedPath::Saved, SAVED_CENTER, [154.0, 680.0], Modifiers::NONE, [-46.0, 0.0]);
    }
}
