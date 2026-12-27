# Profile: MiniMax H3 Image training format

Apply the concept partition in the Core Caption Policy above before choosing wording. A diffusion-transformer architecture does not imply shared caption grammar, text encoders, token budgets, or LoRA compatibility.

## H3 Image training

Use `h3-image` for MiniMax-H3-Image targets. Write the caption the way an H3 Image text-to-image prompt describes a finished image, so training captions and later prompts share one form. Describe what was observed; do not invent content to complete a design.

Write one paragraph of connected prose in this order:

1. **What the image is.** Open with the kind of image (a smartphone selfie, a candid snapshot, a studio portrait, a film still) and then the exact trigger and class noun.
2. **Composition before details.** Give the framing, how much of the subject is visible, the viewpoint and camera height, where the subject sits in the frame, and any meaningful empty space.
3. **A physically readable subject.** Describe the body's orientation to the camera, the visible pose, the hands and what they touch, the gaze and the expression, as one frozen moment.
4. **Controllable details.** Describe clothing, removable accessories, grooming that may change, and the surroundings, from foreground to background.
5. **Look through visible details.** Name the light's direction and quality, colors, materials, depth of field, grain, blur, compression or other image treatment. Do not use quality words such as "high-end", "premium" or "masterpiece".
6. **Text.** Describe the position and visual treatment of lettering under the response task’s text rule. For a shop sign, “white block lettering on a green sign above the door” describes the visible feature. When no lettering is visible, end with "The image contains no text, letters or numbers."

Omit the concept's defining traits, H3 video fields, `[Shot N]` tags, audio, timelines, the aspect ratio and instructions to the model.

## Worked example

Fictional; the trigger is a placeholder.

### H3 Image identity still

```text
A candid smartphone photograph of NORA7, a woman, framed from the waist up and seen from slightly below eye level, standing just left of center against a pale plaster wall. Her body is turned a quarter toward the right while her face turns back to the camera; her right hand rests on the strap of a canvas tote bag on her shoulder, and her left arm hangs relaxed. She smiles with closed lips and looks directly into the lens. Her blonde hair is tied in a loose low ponytail, with a few strands falling across her forehead. She wears a rust-colored knit cardigan over a white T-shirt and small gold hoop earrings. A potted olive tree stands out of focus at the right edge of the frame. Late-afternoon sunlight comes from the left, warming the side of her face and casting a soft shadow on the wall behind her, with mild smartphone sharpening and slightly lifted shadows. The image contains no text, letters or numbers.
```
