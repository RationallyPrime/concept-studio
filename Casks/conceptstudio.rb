# frozen_string_literal: true

cask "conceptstudio" do
  version "1.3.0"
  sha256 "e75a9972d86794a4004177d3a4bfd2c5e95c89182e70260d2e616733c3a9e901"

  url "https://github.com/RationallyPrime/concept-studio/releases/download/v#{version}/ConceptStudio.zip"
  name "ConceptStudio"
  desc "Directs generative films and trains adapters on rented GPUs"
  homepage "https://github.com/RationallyPrime/concept-studio"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on arch: :arm64
  depends_on macos: :sequoia

  app "ConceptStudio.app"

  zap trash: [
    "~/Library/Application Scripts/is.conceptstudio.app",
    "~/Library/Containers/is.conceptstudio.app",
  ]
end
