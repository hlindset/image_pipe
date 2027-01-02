use filtra::IntRect as PixelRect;
use filtra::types::{ColorInterpolation, Input, Primitive, Rect as UserRect};
use resvg::tiny_skia::{IntRect, IntSize, PathSegment, Point, Rect, Transform};
use resvg::usvg::{self, Group, ImageKind, Node, Paint, filter};

use crate::parse::image_pixels;

/// Work units per drawn path or image, whatever its size. Without it, many
/// tiny paths look free: 100,000 of them cover few pixels but take as long
/// to render as about 30 million pixels of layers.
const PER_NODE: f64 = 200.0;

/// Work units per pixel of a stroked curve's control polygon. Stroking
/// subdivides each curve by its length on the canvas, so a chain of curves
/// with far-flung control points costs far more than the area it covers.
/// Measured at about 55 ns per pixel on an Apple M-series laptop, across
/// render sizes from 64 to 1024 pixels, which its calibrated rate puts at
/// about 8.5 units.
const STROKED_CURVE_PER_PX: f64 = 10.0;

/// Work units to apply a filter, whatever its size: planning its buffers and
/// converting what it draws to and from filtra's format.
const PER_FILTER: f64 = 500.0;

/// How far from the origin of its pixmap a rectangle can be drawn, in pixels.
/// resvg draws one for each layer and mask region. tiny-skia drew random
/// polygons reaching 10 million pixels without a panic, but aborted on curves
/// and polygons reaching a billion.
const MAX_RECT_EXTENT: f64 = 1_000_000.0;

/// Pixels held per pixel of an embedded image while resvg decodes it: the
/// decoder's own buffers, its output, and the pixmap that's converted to.
/// Measured on noise at up to 1.8 for PNG, 2.3 for GIF, 2.6 for WebP, and 3.4
/// for JPEG, whose progressive files keep every coefficient.
fn decode_buffers(kind: &ImageKind) -> f64 {
    match kind {
        ImageKind::PNG(_) => 2.0,
        ImageKind::GIF(_) | ImageKind::WEBP(_) => 3.0,
        ImageKind::JPEG(_) => 4.0,
        ImageKind::SVG(_) => 0.0,
    }
}

/// The size of a mask's 8-bit alpha buffer, in pixels per pixel it covers.
const MASK_BUFFER: f64 = 0.25;

/// What rendering a tree at a size will cost, estimated before rendering.
///
/// `work` counts pixels pushed through offscreen pixmaps, weighting filter
/// primitives by how much slower than a plain layer they run. `peak` is the
/// most pixels alive at once at four bytes each, including the canvas and
/// the buffers of masks, filters, and image decoders.
pub struct Cost {
    pub work: u64,
    pub peak: u64,
    pub images: u64,
    pub image_pixels: u64,
    /// How far from the origin of the pixmap it's drawn into any path or
    /// image reaches, in pixels, counting control points and stroke width.
    /// Layers and masks count only past `MAX_RECT_EXTENT`.
    pub extent: f64,
}

/// Walks the tree the way resvg 0.51 renders it, computing each pixmap's size
/// and each node's transform as `render.rs`, `clip.rs`, `mask.rs`, `path.rs`,
/// `image.rs`, and `filter.rs` in resvg do. What resvg skips, the walk skips.
/// Shared definitions are walked once per reference, since resvg renders them
/// once per reference.
pub fn estimate(tree: &usvg::Tree, width: u32, height: u32) -> Cost {
    let size = tree.size();
    let mut walk = Walk {
        work: 0.0,
        live: 0.0,
        peak: 0.0,
        images: 0,
        image_pixels: 0,
        extent: 0.0,
    };
    let ts = Transform::from_scale(width as f32 / size.width(), height as f32 / size.height());
    let canvas = Pixmap { width, height };
    walk.alloc(canvas.area(), |walk| walk.tree(tree, ts, canvas));

    Cost {
        work: walk.work as u64,
        peak: walk.peak as u64,
        images: walk.images,
        image_pixels: walk.image_pixels,
        extent: walk.extent,
    }
}

/// The size of the pixmap being drawn into.
#[derive(Clone, Copy)]
struct Pixmap {
    width: u32,
    height: u32,
}

impl Pixmap {
    fn area(self) -> f64 {
        f64::from(self.width) * f64::from(self.height)
    }

    fn rect(self) -> Option<IntRect> {
        IntRect::from_xywh(0, 0, self.width, self.height)
    }

    /// The pixels of `rect` that lie on the pixmap.
    fn covered(self, rect: Option<Rect>) -> f64 {
        let on_pixmap = |low: f32, high: f32, size: u32| {
            (f64::from(high).min(f64::from(size)) - f64::from(low).max(0.0)).max(0.0)
        };
        rect.map_or(0.0, |rect| {
            on_pixmap(rect.left(), rect.right(), self.width)
                * on_pixmap(rect.top(), rect.bottom(), self.height)
        })
    }
}

/// resvg's `Context`: what limits the size of a layer.
#[derive(Clone, Copy)]
struct Bounds {
    /// Limits layers with filters.
    max: IntRect,
    /// Limits layers without filters.
    needed: IntRect,
}

struct Walk {
    work: f64,
    live: f64,
    peak: f64,
    images: u64,
    image_pixels: u64,
    extent: f64,
}

impl Walk {
    fn alloc(&mut self, pixels: f64, render: impl FnOnce(&mut Self)) {
        self.live += pixels;
        self.peak = self.peak.max(self.live);
        render(self);
        self.live -= pixels;
    }

    fn tree(&mut self, tree: &usvg::Tree, ts: Transform, pixmap: Pixmap) {
        // A layer with filters may be up to five times the pixmap per axis.
        let max = IntRect::from_xywh(
            i32::try_from(pixmap.width)
                .unwrap_or(i32::MAX)
                .saturating_mul(-2),
            i32::try_from(pixmap.height)
                .unwrap_or(i32::MAX)
                .saturating_mul(-2),
            pixmap.width.saturating_mul(5),
            pixmap.height.saturating_mul(5),
        )
        .or_else(|| IntRect::from_ltrb(i32::MIN / 2, i32::MIN / 2, i32::MAX / 2, i32::MAX / 2));
        if let (Some(max), Some(needed)) = (max, pixmap.rect()) {
            self.nodes(tree.root(), &Bounds { max, needed }, ts, pixmap);
        }
    }

    fn nodes(&mut self, parent: &Group, bounds: &Bounds, ts: Transform, pixmap: Pixmap) {
        for node in parent.children() {
            match node {
                Node::Group(group) => {
                    self.group(group, bounds, ts, pixmap);
                }
                Node::Path(path) => self.path(path, bounds, ts, pixmap),
                Node::Image(image) => self.image(image, ts, pixmap),
                Node::Text(text) => {
                    self.group(text.flattened(), bounds, ts, pixmap);
                }
            }
        }
    }

    /// Returns `None` when resvg gives up on the group before drawing it.
    fn group(
        &mut self,
        group: &Group,
        bounds: &Bounds,
        ts: Transform,
        pixmap: Pixmap,
    ) -> Option<()> {
        let ts = ts.pre_concat(group.transform());
        if !group.should_isolate() {
            self.nodes(group, bounds, ts, pixmap);
            return Some(());
        }

        // resvg renders a group with filters without its rotation and skew,
        // and applies them when it draws the layer. A strong skew makes the
        // layer much larger than what it covers on the canvas.
        let filtered = !group.filters().is_empty();
        let rest = if filtered {
            let sx = ts.sx.hypot(ts.ky);
            let sy = ts.kx.hypot(ts.sy);
            Transform::from_row(ts.sx / sx, ts.ky / sx, ts.kx / sy, ts.sy / sy, 0.0, 0.0)
        } else {
            Transform::identity()
        };
        let inverse = rest.invert()?;
        let unrotated = |rect: IntRect| rect.to_rect().transform(inverse)?.round_out();
        let bounds = Bounds {
            max: unrotated(bounds.max)?,
            needed: unrotated(bounds.needed)?,
        };
        let ts = inverse.pre_concat(ts);
        let (rect, shift) = layer_rect(group, &bounds, ts)?;

        // The layer is drawn as a filled rectangle.
        self.reach_rect(rect.to_rect(), rest);

        let ts = shift.pre_concat(ts);
        let layer = Pixmap {
            width: rect.width(),
            height: rect.height(),
        };
        let bounds = Bounds {
            max: bounds.max.translate(-rect.x(), -rect.y())?,
            needed: layer.rect()?,
        };
        self.alloc(layer.area(), |walk| {
            walk.work += layer.area();
            walk.nodes(group, &bounds, ts, layer);
            for filter in group.filters() {
                walk.filter(filter, ts, layer);
            }
            if let Some(clip) = group.clip_path() {
                walk.clip(clip, ts, layer);
            }
            if let Some(mask) = group.mask() {
                walk.mask(mask, &bounds, ts, layer);
            }
        });
        Some(())
    }

    /// A clip path draws into a pixmap as large as the one it clips.
    fn clip(&mut self, clip: &usvg::ClipPath, ts: Transform, pixmap: Pixmap) {
        self.alloc(pixmap.area(), |walk| {
            walk.work += pixmap.area();
            walk.clip_nodes(clip.root(), ts.pre_concat(clip.transform()), pixmap);
            if let Some(inner) = clip.clip_path() {
                walk.clip(inner, ts, pixmap);
            }
            walk.alloc(pixmap.area() * MASK_BUFFER, |_| {});
        });
    }

    /// Inside a clip path, resvg only fills paths, and only a group's own
    /// clip path gives it a layer, as large as the pixmap.
    fn clip_nodes(&mut self, parent: &Group, ts: Transform, pixmap: Pixmap) {
        // Nothing here is a layer that bounds could limit.
        let Some(unit) = IntRect::from_xywh(0, 0, 1, 1) else {
            return;
        };
        let bounds = Bounds {
            max: unit,
            needed: unit,
        };
        for node in parent.children() {
            match node {
                Node::Path(path) => self.path(path, &bounds, ts, pixmap),
                Node::Text(text) => self.clip_nodes(text.flattened(), ts, pixmap),
                Node::Group(group) => {
                    let ts = ts.pre_concat(group.transform());
                    match group.clip_path() {
                        Some(clip) => self.alloc(pixmap.area(), |walk| {
                            walk.work += pixmap.area();
                            walk.clip_nodes(group, ts, pixmap);
                            walk.clip(clip, ts, pixmap);
                        }),
                        None => self.clip_nodes(group, ts, pixmap),
                    }
                }
                Node::Image(_) => {}
            }
        }
    }

    /// A mask draws into a pixmap as large as the one it masks.
    fn mask(&mut self, mask: &usvg::Mask, bounds: &Bounds, ts: Transform, pixmap: Pixmap) {
        if mask.root().children().is_empty() {
            return;
        }
        self.reach_rect(mask.rect().to_rect(), ts);
        self.alloc(pixmap.area(), |walk| {
            walk.work += pixmap.area();
            walk.alloc(pixmap.area() * MASK_BUFFER, |walk| {
                walk.nodes(mask.root(), bounds, ts, pixmap);
            });
            if let Some(inner) = mask.mask() {
                walk.mask(inner, bounds, ts, pixmap);
            }
            walk.alloc(pixmap.area() * MASK_BUFFER, |_| {});
        });
    }

    /// filtra plans which buffers hold the primitives' results, reusing each
    /// once nothing reads it, and allocates each at its largest size. Growing
    /// one briefly holds its old and new memory. A primitive's scratch memory
    /// is freed before the next one runs.
    fn filter(&mut self, filter: &filter::Filter, ts: Transform, pixmap: Pixmap) {
        let (sx, sy) = ts.get_scale();
        let scale = filtra::Transform::new(sx, sy, ts.tx, ts.ty);
        let plan = filtra::Plan::new(filter, scale, pixmap.width, pixmap.height);
        let largest = plan.buffer_size() as f64;
        let bounds = PixelRect::new(0, 0, pixmap.width as i32, pixmap.height as i32);
        let region = covered_pixels(scale, filter.region).intersect(&bounds);
        let subregions = filter.subregions();

        self.work += PER_FILTER;
        self.alloc(plan.buffer_count() as f64 * largest, |walk| {
            walk.alloc(largest, |_| {});
            // filtra renders only the last primitive and its dependencies.
            // Inputs always refer to earlier nodes, so one reverse pass
            // counts each result once, even when several nodes read it.
            let nodes = filter.nodes();
            let mut needed = vec![false; nodes.len()];
            for (i, node) in nodes.iter().enumerate().rev() {
                if i + 1 != nodes.len() && !needed[i] {
                    continue;
                }
                for &input in &node.inputs {
                    if let Input::Result(index) = input {
                        needed[index] = true;
                    }
                }

                let primitive = primitive_cost(&node.primitive, region, sx, sy);
                walk.work += primitive.work;
                if node.color_interpolation == ColorInterpolation::LinearRgb {
                    walk.work += area(region) * CONVERSION;
                }
                walk.alloc(primitive.scratch, |_| {});
                if let Primitive::Image(root) = &node.primitive {
                    let subregion = subregions[i];
                    let rect = covered_pixels(scale, subregion).intersect(&region);
                    walk.filter_image(root, subregion, scale, rect);
                }
            }
        });
    }

    /// `feImage` draws its content straight into its result's buffer.
    fn filter_image(
        &mut self,
        root: &Group,
        subregion: UserRect,
        scale: filtra::Transform,
        rect: PixelRect,
    ) {
        let pixmap = Pixmap {
            width: rect.width(),
            height: rect.height(),
        };
        let Some(bounds) = pixmap.rect() else {
            return;
        };
        let ts = Transform::from_row(
            scale.sx,
            0.0,
            0.0,
            scale.sy,
            subregion.x * scale.sx + scale.tx - rect.x0 as f32,
            subregion.y * scale.sy + scale.ty - rect.y0 as f32,
        );
        let bounds = Bounds {
            max: bounds,
            needed: bounds,
        };
        self.nodes(root, &bounds, ts, pixmap);
    }

    /// Records how far a path or image with the bounds `rect`, drawn with `ts`
    /// and grown by `margin` pixels, reaches from the pixmap's origin.
    fn reach(&mut self, rect: Rect, ts: Transform, margin: f32) {
        self.extent = self.extent.max(distance(rect, ts, margin));
    }

    /// Records how far a rectangle reaches if it can't be drawn that far out.
    fn reach_rect(&mut self, rect: Rect, ts: Transform) {
        let reach = distance(rect, ts, 0.0);
        if reach > MAX_RECT_EXTENT {
            self.extent = self.extent.max(reach);
        }
    }

    fn path(&mut self, path: &usvg::Path, bounds: &Bounds, ts: Transform, pixmap: Pixmap) {
        if !path.is_visible() {
            return;
        }
        let (sx, sy) = ts.get_scale();
        let stroke = path.stroke().map_or(0.0, |s| s.width().get() * sx.max(sy));
        self.reach(path.data().bounds(), ts, stroke);
        if path.stroke().is_some() {
            self.work += STROKED_CURVE_PER_PX * curve_length(path.data(), ts);
        }
        self.work += PER_NODE + pixmap.covered(path.bounding_box().and_then(|r| r.transform(ts)));
        let paints = [
            path.fill().map(|f| f.paint()),
            path.stroke().map(|s| s.paint()),
        ];

        for paint in paints.into_iter().flatten() {
            if let Paint::Pattern(pattern) = paint {
                self.pattern(pattern, bounds, ts);
            }
        }
    }

    /// A pattern's tile is rendered whole, however little of it shows.
    fn pattern(&mut self, pattern: &usvg::Pattern, bounds: &Bounds, ts: Transform) {
        let (sx, sy) = ts.pre_concat(pattern.transform()).get_scale();
        let rect = pattern.rect();
        let Some(size) = IntSize::from_wh(
            (rect.width() * sx).round() as u32,
            (rect.height() * sy).round() as u32,
        ) else {
            return;
        };
        let tile = Pixmap {
            width: size.width(),
            height: size.height(),
        };
        let ts = Transform::from_scale(
            size.width() as f32 / rect.width(),
            size.height() as f32 / rect.height(),
        );
        self.alloc(tile.area(), |walk| {
            walk.work += tile.area();
            if let Some(needed) = tile.rect() {
                let bounds = Bounds {
                    max: bounds.max,
                    needed,
                };
                walk.nodes(pattern.root(), &bounds, ts, tile);
            }
        });
    }

    fn image(&mut self, image: &usvg::Image, ts: Transform, pixmap: Pixmap) {
        if !image.is_visible() {
            return;
        }
        self.reach(image.bounding_box(), ts, 0.0);
        self.work += PER_NODE;

        match image.kind() {
            // resvg renders a nested SVG into its own pixmap, as large as the
            // one it's drawn into.
            ImageKind::SVG(tree) => self.alloc(pixmap.area(), |walk| {
                walk.work += pixmap.area();
                walk.tree(tree, ts, pixmap);
            }),
            ImageKind::PNG(_) | ImageKind::JPEG(_) | ImageKind::GIF(_) | ImageKind::WEBP(_) => {
                let decoded = image_pixels(image.kind()).unwrap_or(0);
                let drawn = pixmap.covered(image.bounding_box().transform(ts));
                self.images += 1;
                self.image_pixels = self.image_pixels.saturating_add(decoded);
                // resvg decodes the image on every draw, then draws it.
                self.work += decoded as f64 + drawn;
                self.alloc(decoded as f64 * decode_buffers(image.kind()), |_| {});
            }
        }
    }
}

/// How far `rect`, transformed by `ts` and grown by `margin` pixels, reaches
/// from the origin. A rect that doesn't transform to a finite one reaches
/// infinitely far.
fn distance(rect: Rect, ts: Transform, margin: f32) -> f64 {
    rect.transform(ts).map_or(f64::INFINITY, |r| {
        let far = r
            .left()
            .abs()
            .max(r.top().abs())
            .max(r.right().abs())
            .max(r.bottom().abs());
        f64::from(far) + f64::from(margin)
    })
}

/// The pixels an isolated group's layer covers and the transform that moves
/// them to its origin, or `None` when resvg doesn't draw the group because
/// none of it shows.
fn layer_rect(group: &Group, bounds: &Bounds, ts: Transform) -> Option<(IntRect, Transform)> {
    let bbox = group.layer_bounding_box()?.transform(ts)?;
    let (x, y) = (bbox.x().floor() as i32, bbox.y().floor() as i32);
    let (width, height) = (bbox.width().ceil(), bbox.height().ceil());
    let (rect, limit) = if group.filters().is_empty() {
        let rect = IntRect::from_xywh(
            x.checked_sub(2)?,
            y.checked_sub(2)?,
            (width as u32).checked_add(4)?,
            (height as u32).checked_add(4)?,
        )?;
        (rect, bounds.needed)
    } else {
        let rect = IntRect::from_xywh(x, y, width.max(1.0) as u32, height.max(1.0) as u32)?;
        (rect, bounds.max)
    };
    let rect = IntRect::from_ltrb(
        rect.left().max(limit.left()),
        rect.top().max(limit.top()),
        rect.right().min(limit.right()),
        rect.bottom().min(limit.bottom()),
    )?;
    // Not just the rect's origin: far from the canvas, resvg's subtraction
    // rounds.
    let shift = |at: f32, origin: i32| -(at - (at - origin as f32));
    let shift = Transform::from_translate(shift(bbox.x(), rect.x()), shift(bbox.y(), rect.y()));
    Some((rect, shift))
}

/// The length on the canvas of the control polygons of a path's curves.
fn curve_length(path: &resvg::tiny_skia::Path, ts: Transform) -> f64 {
    let length = |points: &[Point]| {
        let mut mapped = points.to_vec();
        ts.map_points(&mut mapped);
        mapped
            .windows(2)
            .map(|pair| f64::from(pair[0].distance(pair[1])))
            .sum::<f64>()
    };
    let mut last = Point::zero();
    let mut total = 0.0;
    for segment in path.segments() {
        match segment {
            PathSegment::MoveTo(point) | PathSegment::LineTo(point) => last = point,
            PathSegment::QuadTo(control, point) => {
                total += length(&[last, control, point]);
                last = point;
            }
            PathSegment::CubicTo(first, second, point) => {
                total += length(&[last, first, second, point]);
                last = point;
            }
            PathSegment::Close => {}
        }
    }
    total
}

/// The pixels filtra covers for a rectangle in user space.
fn covered_pixels(ts: filtra::Transform, rect: UserRect) -> PixelRect {
    if !(rect.width > 0.0 && rect.height > 0.0 && ts.sx.abs() > 0.0 && ts.sy.abs() > 0.0) {
        return PixelRect::default();
    }
    let [x0, x1] = [rect.x, rect.x + rect.width].map(|x| x * ts.sx + ts.tx);
    let [y0, y1] = [rect.y, rect.y + rect.height].map(|y| y * ts.sy + ts.ty);
    PixelRect::new(
        x0.min(x1).floor() as i32,
        y0.min(y1).floor() as i32,
        x0.max(x1).ceil() as i32,
        y0.max(y1).ceil() as i32,
    )
}

fn area(rect: PixelRect) -> f64 {
    f64::from(rect.width()) * f64::from(rect.height())
}

/// Work units per pixel to convert a primitive's input or result between
/// sRGB and linear light.
const CONVERSION: f64 = 1.0;

struct PrimitiveCost {
    work: f64,
    /// Pixels of memory filtra's kernel holds besides its input and result.
    scratch: f64,
}

/// What filtra does for one primitive over the filter region: a fixed cost,
/// how much slower than compositing a plain layer it runs per pixel, and the
/// memory it needs.
///
/// Measured on an Apple M-series laptop, where a layer takes about 2.5 ns per
/// pixel, every primitive took less time than its estimate, at 1 to 1,000,000
/// pixels.
fn primitive_cost(
    primitive: &Primitive<Group>,
    region: PixelRect,
    sx: f32,
    sy: f32,
) -> PrimitiveCost {
    let (width, height) = (f64::from(region.width()), f64::from(region.height()));
    let (sx, sy) = (f64::from(sx), f64::from(sy));
    let blur = |x: f32, y: f32| blur_planes(width, height, f64::from(x) * sx, f64::from(y) * sy);

    let (fixed, weight, scratch) = match primitive {
        Primitive::GaussianBlur(b) => (1000.0, 5.0, blur(b.std_dev_x, b.std_dev_y)),
        Primitive::DropShadow(s) => (1000.0, 6.0, blur(s.std_dev_x, s.std_dev_y)),
        Primitive::Morphology(m) => {
            // One image between the vertical and horizontal pass, and the rows
            // of one window, whose vector can double as it grows.
            let window =
                (2.0 * (f64::from(m.radius_y) * sy).round() + 1.0).clamp(1.0, height + 1.0);
            (300.0, 3.0, width * height + 3.0 * width * (window + 1.0))
        }
        Primitive::ConvolveMatrix(c) => {
            // One row of four floats per pixel for each row of the matrix.
            let (columns, rows) = (f64::from(c.order_x), f64::from(c.order_y));
            (
                300.0,
                2.0 + 0.2 * columns * rows,
                4.0 * rows * (width + columns + 8.0),
            )
        }
        Primitive::DiffuseLighting(_) | Primitive::SpecularLighting(_) => (300.0, 4.0, 0.0),
        // Seeding the noise takes far longer than a small region.
        Primitive::Turbulence(t) => (
            4000.0,
            1.0 + 2.0 * f64::from(t.num_octaves.clamp(1, 24)),
            0.0,
        ),
        Primitive::DisplacementMap(_) => (300.0, 2.0, 0.0),
        _ => (300.0, 2.0, 0.0),
    };
    PrimitiveCost {
        work: fixed + width * height * weight,
        scratch: scratch + KERNEL_ROWS * (width + 64.0),
    }
}

/// Rows of pixels a kernel holds at most, besides whole images: a blur's ring
/// of 13 rows at twice the depth, and a padded row.
const KERNEL_ROWS: f64 = 32.0;

/// The memory of a blur's intermediate images. filtra halves an axis while
/// its standard deviation is over 2 pixels, blurs the small image, and
/// doubles it back. It holds two of these images at a time, padded by 32
/// pixels on each side, and a third while one grows.
fn blur_planes(width: f64, height: f64, std_dev_x: f64, std_dev_y: f64) -> f64 {
    if std_dev_x <= 2.0 && std_dev_y <= 2.0 {
        return 0.0;
    }
    let halved = |size: f64, std_dev: f64| {
        if std_dev > 2.0 {
            size / 2.0 + 6.0
        } else {
            size
        }
    };
    3.0 * (halved(width, std_dev_x) + 64.0) * halved(height, std_dev_y)
}
