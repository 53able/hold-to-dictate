/** @type {import('semantic-release').GlobalConfig} */
module.exports = {
  branches: ["main"],
  tagFormat: "v${version}",
  plugins: [
    ["@semantic-release/commit-analyzer", { preset: "conventionalcommits", presetConfig: {} }],
    ["@semantic-release/release-notes-generator", { preset: "conventionalcommits", presetConfig: {} }],
    [
      "@semantic-release/exec",
      { prepareCmd: "Scripts/package-release.sh ${nextRelease.version}" },
    ],
    [
      "@semantic-release/github",
      {
        assets: [
          { path: "dist/HoldToDictate-*-macos.zip", label: "HoldToDictate (macOS, ad-hoc signed)" },
          { path: "dist/HoldToDictate-*-macos.zip.sha256", label: "SHA-256" },
        ],
      },
    ],
  ],
};
