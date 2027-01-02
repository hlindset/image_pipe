# Changelog

This changelog follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Releases use [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- SVGs render with resvg 0.51.0, up from 0.48.1. Some look different.
  Every cached image, not only SVGs, misses once after the upgrade, because
  cache keys and ETags include the resvg version.
  [resvg's changelog](https://github.com/linebender/resvg/blob/v0.51.0/CHANGELOG.md)
  lists every difference. The most visible are:
  - Filters inside rotated or skewed groups rotate and skew with the group.
  - `feDisplacementMap` no longer applies its `scale` twice, `feOffset` clips
    its result to its own subregion, and `flood-color="currentColor"` no longer
    draws black.
  - Gradients inherit `gradientTransform` through `href`, and gradients and
    masks support `color-interpolation="linearRGB"`.
  - `pathLength` scales dashes, and `<symbol>` supports `x`, `y`, `width`, and
    `height`.
  - `mix-blend-mode: plus-lighter` is supported.
  - An XML comment (`<!-- -->`) in a `<style>` element no longer cuts off the
    rules after it.
  - A `clip-path` that refers to something other than a `<clipPath>` no longer
    hides the element.
- Filters count differently toward ImagePipe's `max_render_work` limit, since
  they render faster. A blur counts for about a third of what it did or less,
  and `feMorphology` and `feConvolveMatrix` with large kernels for much less.
  Simple filters such as `feOffset` and `feColorMatrix` count for two to three
  times as much. Only filter steps that contribute to the final result
  count toward `max_render_work` and the memory limit (`max_render_pixels`).
  Some SVGs that were rejected now render, and a few that rendered may be
  rejected.

### Fixed

- Rendering could hold more memory than ImagePipe's `max_render_pixels` limit
  allows, because the estimate missed some of what masks, filters, and
  embedded images and SVGs need. SVGs that need more than the limit are now
  rejected, so raise `max_render_pixels` if ones you trust start to fail. While
  it's decoded, an embedded JPEG counts for four times its pixels, WebP and
  GIF for three times, and PNG for twice.
- An embedded GIF whose header gives a smaller size than its first frame got
  past the limit on embedded image pixels. The limit now applies to the
  frame's size.

## [0.1.0] - 2026-10-13

### Added

- Rendering SVG for ImagePipe with resvg, through a precompiled native
  library. Rendering never reads files or opens connections, draws text only
  in the fonts it's given, and accepts embedded PNG, JPEG, GIF, and WebP
  images and SVGs nested two levels deep. It bounds how far entities and
  `<use>` can expand, and how much text it lays out, before parsing, and
  estimates the cost of a render before it renders, so ImagePipe can reject
  an SVG that's too expensive.

[Unreleased]: https://github.com/hlindset/image_pipe/compare/image_pipe_svg-v0.1.0...HEAD
[0.1.0]: https://github.com/hlindset/image_pipe/releases/tag/image_pipe_svg-v0.1.0
