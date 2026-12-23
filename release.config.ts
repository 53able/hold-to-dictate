import type { GlobalConfig } from "semantic-release";

export default {
  branches: ["main"],
  tagFormat: "v${version}",
  plugins: [
    ["@semantic-release/commit-analyzer", { preset: "conventionalcommits", presetConfig: {} }],
    ["@semantic-release/release-notes-generator", { preset: "conventionalcommits", presetConfig: {} }],
    [
      "@semantic-release/exec",
      { prepareCmd: "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --no-project python -I Scripts/package_release.py ${nextRelease.version}" },
    ],
    [
      "@semantic-release/github",
      {
        assets: [
          ...(process.env.UPDATE_PUBLIC_KEY ? [{ path: "dist/update.json", label: "Signed update manifest" }] : []),
          { path: "dist/HoldToDictate-*-macos.dmg", label: "HoldToDictate (macOS, ad-hoc signed)" },
          { path: "dist/HoldToDictate-*-macos.dmg.sha256", label: "SHA-256" },
        ],
      },
    ],
  ],
} satisfies GlobalConfig;
