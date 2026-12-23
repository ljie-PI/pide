local pr_body = require("pide.pr.body")
local util = require("pide.util")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("pr.body unit")

local ROOT = util.normalize_path(helpers.REPO_ROOT)
local OUTSIDE = util.normalize_path(vim.fn.fnamemodify(ROOT, ":h")) .. "/escape.png"

suite.test("is_external_media_url accepts http, https, and protocol-relative URLs only", function()
  helpers.assert_eq(pr_body.is_external_media_url("https://cdn.example.com/a.png"), true)
  helpers.assert_eq(pr_body.is_external_media_url("http://example.com/shot.webp?v=1"), true)
  helpers.assert_eq(pr_body.is_external_media_url("//cdn.example.com/shot.gif"), true)
  helpers.assert_eq(pr_body.is_external_media_url("  https://cdn.example.com/a.png  "), true)

  helpers.assert_eq(pr_body.is_external_media_url("assets/preview.png"), false)
  helpers.assert_eq(pr_body.is_external_media_url("https://cdn.example.com/has space.png"), false)
  helpers.assert_eq(pr_body.is_external_media_url(""), false)
  helpers.assert_eq(pr_body.is_external_media_url("   "), false)
  helpers.assert_eq(pr_body.is_external_media_url(nil), false)
  helpers.assert_eq(pr_body.is_external_media_url(42), false)
end)

suite.test(
  "extract_markdown_images parses local, external, angle-bracket, and titled targets",
  function()
    local text = table.concat({
      "Intro ![arch](https://cdn.example.com/arch.png)",
      'Local ![shot](assets/ui.png "UI preview")',
      "Spaced ![space](<assets/my shot.webp>)",
      "Empty ![](//cdn.example.com/banner.gif)",
    }, "\n")

    local imgs = pr_body.extract_markdown_images(text)
    helpers.assert_eq(#imgs, 4)
    helpers.assert_eq(
      imgs[1],
      { alt = "arch", target = "https://cdn.example.com/arch.png", external = true }
    )
    helpers.assert_eq(imgs[2], { alt = "shot", target = "assets/ui.png", external = false })
    helpers.assert_eq(imgs[3], { alt = "space", target = "assets/my shot.webp", external = false })
    helpers.assert_eq(
      imgs[4],
      { alt = "", target = "//cdn.example.com/banner.gif", external = true }
    )
    helpers.assert_eq(pr_body.extract_markdown_images(""), {})
    helpers.assert_eq(pr_body.extract_markdown_images(nil), {})
  end
)

suite.test(
  "sync_media_section appends UI Media, normalizes paths, and rejects path escapes",
  function()
    local updated, local_media = pr_body.sync_media_section("## Summary\n- changes", ROOT, {
      ROOT .. "/assets/preview.png",
      "assets/second.webp",
      "https://cdn.example.com/hosted.png?sig=1",
      "../escape.png",
      OUTSIDE,
      "",
    })

    helpers.assert_eq(local_media, { "assets/preview.png", "assets/second.webp" })
    helpers.assert_contains(updated, "## UI Media")
    helpers.assert_contains(updated, "- ![preview.png](assets/preview.png)")
    helpers.assert_contains(updated, "- ![second.webp](assets/second.webp)")
    helpers.assert_contains(updated, "- ![hosted.png](https://cdn.example.com/hosted.png?sig=1)")
    assert(not updated:find("escape.png", 1, true), "path escape must be rejected")
  end
)

suite.test(
  "sync_media_section deduplicates existing images and preserves surrounding sections",
  function()
    local body = table.concat({
      "## Summary",
      "- Inline ![inline](assets/inline.png)",
      "",
      "## ui media",
      "Custom notes:",
      "- ![hosted](https://cdn.example.com/hosted.png)",
      "- ![a.png](assets/a.png)",
      "",
      "## Merge Danger",
      "- Low risk",
    }, "\n")

    local updated, local_media = pr_body.sync_media_section(body, ROOT, {
      "assets/inline.png",
      "assets/a.png",
      "https://cdn.example.com/hosted.png",
      "assets/b.webp",
    })

    helpers.assert_eq(local_media, { "assets/a.png", "assets/inline.png", "assets/b.webp" })
    helpers.assert_contains(updated, "## ui media\nCustom notes:")
    helpers.assert_contains(updated, "- ![b.webp](assets/b.webp)")
    helpers.assert_contains(updated, "## Merge Danger\n- Low risk")
    local _, count_a = updated:gsub("assets/a%.png", "")
    local _, count_inline = updated:gsub("assets/inline%.png", "")
    helpers.assert_eq(count_a, 1)
    helpers.assert_eq(count_inline, 1)
  end
)

suite.test(
  "sync_media_section removes requested entries and drops empty UI Media heading",
  function()
    local body = table.concat({
      "## Summary",
      "- work",
      "",
      "## UI Media",
      "- ![only.png](assets/only.png)",
      "",
      "## Notes",
      "- trailing",
    }, "\n")

    local updated, local_media = pr_body.sync_media_section(
      body,
      ROOT,
      {},
      { removed = { "assets/only.png" } }
    )
    helpers.assert_eq(local_media, {})
    assert(not updated:find("## UI Media", 1, true), "empty UI Media heading must be removed")
    helpers.assert_contains(updated, "## Summary\n- work")
    helpers.assert_contains(updated, "## Notes\n- trailing")
  end
)

suite.test(
  "sync_media_section keeps heading when external URLs remain after local removal",
  function()
    local body = table.concat({
      "## Summary",
      "- work",
      "",
      "## UI Media",
      "Comparison notes:",
      "- ![hosted](https://cdn.example.com/hosted.png)",
      "- ![local.png](assets/local.png)",
    }, "\n")

    local updated, local_media = pr_body.sync_media_section(
      body,
      ROOT,
      {},
      { removed = { ROOT .. "/assets/local.png" } }
    )
    helpers.assert_eq(local_media, {})
    helpers.assert_contains(updated, "## UI Media")
    helpers.assert_contains(updated, "Comparison notes:")
    helpers.assert_contains(updated, "https://cdn.example.com/hosted.png")
    assert(not updated:find("assets/local.png", 1, true))
  end
)

suite.test("sync_media_section returns body unchanged on no-op sync", function()
  local raw = "## Summary\n- untouched\n\n## UI Media\n- ![shot.png](assets/shot.png)"
  local updated, local_media = pr_body.sync_media_section(raw, ROOT, { "assets/shot.png" })
  helpers.assert_eq(updated, raw)
  helpers.assert_eq(local_media, { "assets/shot.png" })
end)

suite.run()
