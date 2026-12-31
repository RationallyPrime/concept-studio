# One build graph keeps the isolated runtimes on their original native libraries.
# Only the final target needs a tag. No intermediate registry or published templates.
target "render-runtime" {
  dockerfile = "pod/images/Dockerfile.render"
  target = "render-runtime"
}

target "agent-base" {
  dockerfile = "pod/images/Dockerfile.base"
  args = { CUDA_IMAGE = "render-runtime" }
  contexts = { render-runtime = "target:render-runtime" }
}

target "h3-trainer" {
  dockerfile = "pod/images/Dockerfile.aitoolkit"
  args = { BASE_IMAGE = "agent-base" }
  contexts = { agent-base = "target:agent-base" }
}

target "report-trainer" {
  dockerfile = "pod/images/Dockerfile.captioning"
  args = { BASE_IMAGE = "agent-base", TRAINER_IMAGE = "h3-trainer" }
  contexts = { agent-base = "target:agent-base", h3-trainer = "target:h3-trainer" }
}

target "production" {
  dockerfile = "pod/images/Dockerfile.production"
  args = { TRAINER_IMAGE = "report-trainer" }
  contexts = { report-trainer = "target:report-trainer" }
  tags = ["concept-studio-production:dev"]
}

target "refpack-serverless" {
  dockerfile = "pod/images/Dockerfile.serverless-refpack"
  args = { TRAINER_IMAGE = "h3-trainer" }
  contexts = { h3-trainer = "target:h3-trainer" }
  tags = ["concept-studio-refpack-serverless:dev"]
}

target "render-serverless" {
  dockerfile = "pod/images/Dockerfile.serverless-render"
  args = { RENDER_IMAGE = "render-runtime" }
  contexts = { render-runtime = "target:render-runtime" }
  tags = ["concept-studio-render-serverless:dev"]
}

target "ltx-serverless" {
  dockerfile = "pod/images/Dockerfile.serverless-ltx"
  args = { RENDER_IMAGE = "render-runtime" }
  contexts = { render-runtime = "target:render-runtime" }
  tags = ["concept-studio-ltx-serverless:dev"]
}

target "still-serverless" {
  dockerfile = "pod/images/Dockerfile.serverless-still"
  args = { RENDER_IMAGE = "render-runtime" }
  contexts = { render-runtime = "target:render-runtime" }
  tags = ["concept-studio-still-serverless:dev"]
}

target "cockpit-serverless" {
  dockerfile = "pod/images/Dockerfile.serverless-cockpit"
  contexts = { render-serverless = "target:render-serverless" }
  tags = ["concept-studio-cockpit-serverless:dev"]
}

target "solar-serverless" {
  dockerfile = "pod/images/Dockerfile.serverless-solar"
  contexts = { render-serverless = "target:render-serverless" }
  tags = ["concept-studio-solar-serverless:dev"]
}

target "solar-native" {
  dockerfile = "pod/images/Dockerfile.solar-native"
  target = "native"
  tags = ["concept-studio-solar-native:dev"]
}

target "solar-fusion" {
  dockerfile = "pod/images/Dockerfile.solar-native"
  target = "fusion"
  tags = ["concept-studio-solar-fusion:dev"]
}

target "reframe-serverless" {
  dockerfile = "pod/images/Dockerfile.serverless-reframe"
  contexts = { render-serverless = "target:render-serverless" }
  tags = ["concept-studio-reframe-serverless:dev"]
}

target "solar-quant" {
  dockerfile = "pod/images/Dockerfile.solar-native"
  target = "quant"
  tags = ["concept-studio-solar-quant:dev"]
}

target "perform-line" {
  dockerfile = "pod/images/Dockerfile.solar-native"
  target = "speech"
  tags = ["concept-studio-perform-line:dev"]
}
