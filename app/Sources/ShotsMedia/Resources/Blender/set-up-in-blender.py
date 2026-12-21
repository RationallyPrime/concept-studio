"""Sets up a ConceptStudio shot in Blender.

In Blender's Scripting workspace, choose Text > Open, pick this file and press Run Script. Keep it in its folder,
beside the shot's .usda file.

The shot opens as a new scene. Everything already in the Blender file stays as it is.
"""

import json
from math import radians
from pathlib import Path

import bpy


def shot_folder():
    here = Path(__file__)
    if here.is_file():
        return here.parent
    # In the Text Editor, __file__ is the text's name inside the Blender file.
    text = bpy.data.texts.get(here.name)
    if text and text.filepath:
        return Path(bpy.path.abspath(text.filepath)).parent
    raise RuntimeError("Open this script from the shot's folder, then run it again.")


def key_motion(scene, objects):
    """USD plays motion from the file. Turn it into keys on every frame, so it can be edited and moved."""
    moving = [item for item in objects if item.constraints]
    if not moving:
        return
    for item in scene.objects:
        item.select_set(item in moving)
    for item in moving:
        item.rotation_mode = "QUATERNION"
    bpy.context.view_layer.objects.active = moving[0]
    bpy.ops.nla.bake(
        frame_start=scene.frame_start,
        frame_end=scene.frame_end,
        only_selected=True,
        visual_keying=True,
        clear_constraints=True,
        use_current_action=True,
        bake_types={"OBJECT"},
    )
    for item in moving:
        item.select_set(False)


def add_sound(scene, path):
    editor = scene.sequence_editor_create()
    strips = editor.strips if hasattr(editor, "strips") else editor.sequences
    strips.new_sound(name="Guide audio", filepath=str(path), channel=1, frame_start=0)
    # Drop frames before letting the picture fall behind the sound.
    scene.sync_mode = "AUDIO_SYNC"


def add_backdrop(camera, path):
    camera.show_background_images = True
    backdrop = camera.background_images.new()
    backdrop.image = bpy.data.images.load(str(path))
    backdrop.alpha = 1


def set_up(folder):
    layer = next(folder.glob("*.usda"))
    scene = bpy.data.scenes.new(layer.stem)
    bpy.context.window.scene = scene
    scene.render.fps, scene.render.fps_base = 24, 1
    caches = set(bpy.data.cache_files)
    bpy.ops.wm.usd_import(filepath=str(layer))

    # The layer's material folder arrives as an empty. Every other empty carries a ConceptStudio property.
    for item in list(scene.objects):
        if (
            item.type == "EMPTY"
            and "conceptstudio_id" not in item
            and "conceptstudio_shot" not in item
        ):
            bpy.data.objects.remove(item)
    objects = list(scene.objects)
    shot = json.loads(
        next(item["conceptstudio_shot"] for item in objects if "conceptstudio_shot" in item)
    )
    scene.name = shot["name"]
    scene.render.fps = shot["fps"]
    scene.render.resolution_x, scene.render.resolution_y = shot["width"], shot["height"]
    scene.render.resolution_percentage = 100
    scene.render.pixel_aspect_x = scene.render.pixel_aspect_y = 1
    scene.frame_start, scene.frame_end = 0, shot["frames"] - 1
    scene.camera = next(item for item in objects if item.type == "CAMERA")
    for cue in shot["cues"]:
        scene.timeline_markers.new(cue["name"], frame=cue["frame"])

    for item in objects:
        if item.type == "MESH":
            item.data.set_sharp_from_angle(angle=radians(30))  # Boxes keep their edges.
    key_motion(scene, objects)
    bpy.data.batch_remove(
        [cache for cache in bpy.data.cache_files if cache not in caches and not cache.users]
    )
    if (folder / "guide-audio.m4a").exists():
        add_sound(scene, folder / "guide-audio.m4a")
    if (folder / "backdrop.png").exists():
        add_backdrop(scene.camera.data, folder / "backdrop.png")

    scene.frame_set(0)
    for area in bpy.context.window.screen.areas:
        if area.type == "VIEW_3D":
            area.spaces.active.region_3d.view_perspective = "CAMERA"
    return scene


if __name__ == "__main__":
    set_up(shot_folder())
