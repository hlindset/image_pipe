//! Checks the cost estimate's peak against the memory rendering really
//! allocates, since an estimate below it would let an SVG past the budget
//! that protects the VM.

use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;

use proptest::prelude::*;
use resvg::usvg::FontdbResolver;

use crate::cost;
use crate::parse::{Limits, parse};
use crate::render::render;

/// The system allocator, recording the most bytes each thread holds. resvg
/// renders on the calling thread, so tests running in parallel don't mix.
struct Recording;

thread_local! {
    static LIVE: Cell<isize> = const { Cell::new(0) };
    static PEAK: Cell<isize> = const { Cell::new(0) };
}

fn grow(bytes: isize) {
    LIVE.with(|live| {
        live.set(live.get() + bytes);
        PEAK.with(|peak| peak.set(peak.get().max(live.get())));
    });
}

// SAFETY: every call is passed on to the system allocator unchanged. The
// thread locals are plain cells that never allocate or run a destructor.
unsafe impl GlobalAlloc for Recording {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        grow(layout.size() as isize);
        unsafe { System.alloc(layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        grow(layout.size() as isize);
        unsafe { System.alloc_zeroed(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        grow(-(layout.size() as isize));
        unsafe { System.dealloc(ptr, layout) }
    }

    // Moving an allocation holds the old and the new one at once.
    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        grow(size as isize);
        grow(-(layout.size() as isize));
        unsafe { System.realloc(ptr, layout, size) }
    }
}

#[global_allocator]
static ALLOCATOR: Recording = Recording;

const LIMITS: Limits = Limits {
    max_elements: 200_000,
    max_image_pixels: 40_000_000,
    max_entity_expansion: 1_000_000,
    max_text_per_element: 10_000,
    max_text: 1_000_000,
};

/// Memory that isn't pixels: path geometry, filtra's plan, and its two
/// 64 KB color tables, which it builds once.
const SLACK: u64 = 256 * 1024;

fn svg(body: &str) -> String {
    format!(
        r#"<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100" viewBox="0 0 100 100">{body}</svg>"#
    )
}

/// The estimated peak and the measured one, in bytes.
fn peaks(svg: &str, width: u32, height: u32) -> (u64, u64) {
    let tree = parse(svg.as_bytes(), &FontdbResolver::default(), &LIMITS).unwrap();
    let estimated = cost::estimate(&tree, width, height).peak * 4;
    let before = LIVE.get();
    PEAK.set(before);
    let mut pixels = vec![0; width as usize * height as usize * 4];
    render(&tree, width, height, &mut pixels);
    (estimated, (PEAK.get() - before) as u64)
}

/// Fails when rendering holds more than estimated, or when the estimate is
/// more than `factor` times too high.
fn assert_covered(name: &str, svg: &str, width: u32, height: u32, factor: f64) {
    let (estimated, measured) = peaks(svg, width, height);
    println!(
        "{name} {width}x{height}: estimated {estimated}, measured {measured}, ratio {:.2}",
        estimated as f64 / measured as f64
    );
    assert!(
        measured <= estimated + SLACK,
        "{name} at {width}x{height}: estimated {estimated} bytes, measured {measured}"
    );
    assert!(
        estimated as f64 <= measured as f64 * factor + SLACK as f64,
        "{name} at {width}x{height}: estimated {estimated} bytes, measured only {measured}"
    );
}

fn filtered(primitives: &str) -> String {
    svg(&format!(
        r#"<filter id="f" x="0" y="0" width="1" height="1">{primitives}</filter><rect width="100" height="100" fill="red" filter="url(#f)"/>"#
    ))
}

#[test]
fn filter_cost_counts_only_inputs_that_reach_the_result() {
    let estimate = |primitives: &str| {
        let svg = filtered(primitives);
        let tree = parse(svg.as_bytes(), &FontdbResolver::default(), &LIMITS).unwrap();
        cost::estimate(&tree, 100, 100)
    };
    let pixel = "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==";
    let branch =
        format!(r#"<feImage href="{pixel}"/><feMorphology radius="50" result="expanded"/>"#);

    let flood = estimate("<feFlood/>");
    let unused = estimate(&format!("{branch}<feFlood/>"));
    assert_eq!((unused.images, unused.image_pixels), (0, 0));
    assert_eq!((unused.work, unused.peak), (flood.work, flood.peak));

    let blend = estimate(&format!(
        r#"{branch}<feImage href="{pixel}" result="other"/><feBlend in="expanded" in2="other"/>"#
    ));
    assert_eq!((blend.images, blend.image_pixels), (2, 2));
    assert!(blend.peak > flood.peak);

    let shared = estimate(&format!(
        r#"{branch}<feBlend in="expanded" in2="expanded"/>"#
    ));
    assert_eq!((shared.images, shared.image_pixels), (1, 1));
}

#[test]
fn peak_covers_each_filter_primitive() {
    let row = "1 ".repeat(60);
    let cases = [
        r#"<feGaussianBlur stdDeviation="0.2"/>"#.to_string(),
        r#"<feGaussianBlur stdDeviation="1"/>"#.to_string(),
        r#"<feGaussianBlur stdDeviation="10"/>"#.to_string(),
        r#"<feGaussianBlur stdDeviation="10 0"/>"#.to_string(),
        r#"<feGaussianBlur stdDeviation="0 1"/>"#.to_string(),
        r#"<feGaussianBlur stdDeviation="0 10"/>"#.to_string(),
        r#"<feDropShadow stdDeviation="3" dx="4" dy="4"/>"#.to_string(),
        r#"<feDropShadow stdDeviation="0 9" dx="40" dy="4"/>"#.to_string(),
        r#"<feMorphology radius="1"/>"#.to_string(),
        r#"<feMorphology radius="20" operator="dilate"/>"#.to_string(),
        r#"<feMorphology radius="500" operator="dilate"/>"#.to_string(),
        r#"<feMorphology radius="22" y="33" height="60"/>"#.to_string(),
        format!(r#"<feConvolveMatrix order="1 60" kernelMatrix="{row}"/>"#),
        format!(r#"<feConvolveMatrix order="60 1" kernelMatrix="{row}"/>"#),
        r#"<feConvolveMatrix kernelMatrix="1 2 1 2 4 2 1 2 1"/>"#.to_string(),
        r#"<feDiffuseLighting><feDistantLight/></feDiffuseLighting>"#.to_string(),
        r#"<feSpecularLighting><fePointLight z="9"/></feSpecularLighting>"#.to_string(),
        r#"<feTurbulence baseFrequency="0.1" numOctaves="2" stitchTiles="stitch"/>"#.to_string(),
        r#"<feDisplacementMap in2="SourceAlpha" scale="9"/>"#.to_string(),
        r#"<feFlood width="9" height="9"/><feTile/>"#.to_string(),
        r#"<feComponentTransfer><feFuncR type="gamma"/></feComponentTransfer>"#.to_string(),
        r#"<feColorMatrix type="hueRotate" values="90"/>"#.to_string(),
        r#"<feOffset dx="9"/>"#.to_string(),
        r#"<feBlend in2="SourceAlpha" mode="hue"/>"#.to_string(),
        r#"<feComposite in2="SourceAlpha" operator="xor"/>"#.to_string(),
    ];
    for case in cases {
        for (width, height) in [(512, 512), (16, 6000), (6000, 16)] {
            assert_covered(
                &case[..case.len().min(70)],
                &filtered(&case),
                width,
                height,
                3.0,
            );
        }
    }
}

#[test]
fn peak_covers_results_a_filter_keeps() {
    let kept: String = (0..20)
        .map(|i| format!(r#"<feOffset in="SourceGraphic" dx="{i}" result="r{i}"/>"#))
        .collect();
    let read: String = (0..20)
        .map(|i| format!(r#"<feMergeNode in="r{i}"/>"#))
        .collect();
    let merged = filtered(&format!("{kept}<feMerge>{read}</feMerge>"));
    assert_covered("20 kept results", &merged, 512, 512, 1.5);

    let chain = r#"<feGaussianBlur stdDeviation="3"/><feMorphology radius="3"/>"#.repeat(50);
    assert_covered("100 chained results", &filtered(&chain), 256, 256, 3.0);

    // Each result is larger than the one before, so buffers grow.
    let growing: String = (1..20)
        .map(|i| {
            let size = i * 5;
            format!(r#"<feFlood width="{size}" height="{size}" result="r{i}"/>"#)
        })
        .collect();
    let read: String = (1..20)
        .map(|i| format!(r#"<feMergeNode in="r{i}"/>"#))
        .collect();
    let growing = filtered(&format!("{growing}<feMerge>{read}</feMerge>"));
    assert_covered("growing results", &growing, 512, 512, 4.0);
}

#[test]
fn peak_covers_layers() {
    let nest = |open: &str| {
        format!(
            "{}<rect width='100' height='100'/>{}",
            open.repeat(8),
            "</g>".repeat(8)
        )
    };
    let masks: String = (0..8)
        .map(|i| {
            format!(
                r#"<mask id="m{i}" mask="url(#m{})"><rect width="100" height="100" fill="white"/></mask>"#,
                i + 1
            )
        })
        .collect();
    let clips: String = (0..8)
        .map(|i| {
            format!(
                r#"<clipPath id="c{i}" clip-path="url(#c{})"><rect width="100" height="100"/></clipPath>"#,
                i + 1
            )
        })
        .collect();
    let children: String = (0..8)
        .map(|i| {
            format!(
                r#"<clipPath id="k{i}"><rect width="100" height="100" clip-path="url(#k{})"/></clipPath>"#,
                i + 1
            )
        })
        .collect();
    let blur = r#"<filter id="f" x="-3" y="-3" width="7" height="7"><feGaussianBlur stdDeviation="4"/></filter>"#;
    let inner = |body: &str| {
        let encoded: String = svg(body).bytes().map(|b| format!("%{b:02X}")).collect();
        format!(r#"<image width="100" height="100" href="data:image/svg+xml,{encoded}"/>"#)
    };

    let cases = [
        ("nested opacity", nest(r#"<g opacity="0.9">"#), 1.3),
        ("nested masks", format!(r##"{masks}<mask id="m8"/><rect width="100" height="100" mask="url(#m0)"/>"##), 1.3),
        ("nested clip paths", format!(r##"{clips}<rect width="100" height="100" clip-path="url(#c0)"/>"##), 1.3),
        ("clipped clip path children", format!(r##"{children}<clipPath id="k8"/><rect width="100" height="100" clip-path="url(#k0)"/>"##), 1.3),
        ("blur past the canvas", format!(r##"{blur}<rect width="100" height="100" filter="url(#f)"/>"##), 3.0),
        ("nested blurs", format!(r##"{blur}<g filter="url(#f)"><g filter="url(#f)"><rect width="100" height="100"/></g></g>"##), 3.0),
        ("skewed blur", format!(r##"{blur}<g transform="skewX(80)"><rect width="100" height="100" filter="url(#f)"/></g>"##), 3.0),
        ("rotated blur", format!(r##"{blur}<g transform="rotate(30)"><rect width="100" height="100" filter="url(#f)"/></g>"##), 3.0),
        ("nested SVG", inner(&nest(r#"<g opacity="0.9">"#)), 1.3),
        ("nested SVG in a blur", format!(r##"{blur}<g filter="url(#f)">{}</g>"##, inner("<g opacity='0.5'><rect width='100' height='100'/></g>")), 3.0),
        ("blur in a nested SVG in a blur", format!(r##"{blur}<g filter="url(#f)">{}</g>"##, inner(&format!(r##"{blur}<rect width="100" height="100" filter="url(#f)"/>"##))), 3.0),
        ("feImage", r##"<g id="s"><g opacity="0.5"><rect width="100" height="100"/></g></g><filter id="f"><feImage href="#s"/></filter><rect width="100" height="100" filter="url(#f)"/>"##.to_string(), 3.0),
        ("pattern", r##"<pattern id="p" width="300" height="300" patternUnits="userSpaceOnUse"><g opacity="0.5"><rect width="300" height="300"/></g></pattern><rect width="100" height="100" fill="url(#p)"/>"##.to_string(), 1.3),
    ];
    for (name, body, factor) in cases {
        assert_covered(name, &svg(&body), 200, 200, factor);
    }
}

fn primitive() -> impl Strategy<Value = String> {
    let input = prop_oneof![
        Just("SourceGraphic".to_string()),
        Just("SourceAlpha".to_string()),
        (0..6u8).prop_map(|i| format!("r{i}")),
    ];
    let kind = prop_oneof![
        (0..40u8, 0..40u8)
            .prop_map(|(x, y)| ("feGaussianBlur", format!(r#"stdDeviation="{x} {y}""#))),
        (0..40u8, 0..40u8).prop_map(|(x, y)| ("feMorphology", format!(r#"radius="{x} {y}""#))),
        (0..30i8, -30..30i8).prop_map(|(x, y)| (
            "feDropShadow",
            format!(r#"dx="{x}" dy="{y}" stdDeviation="{x}""#)
        )),
        (-50..50i8).prop_map(|x| ("feOffset", format!(r#"dx="{x}""#))),
        Just(("feBlend", String::new())),
        Just(("feTile", String::new())),
        Just(("feFlood", String::new())),
    ];
    let subregion = prop_oneof![
        Just(String::new()),
        (0..80u8, 0..80u8, 1..100u8, 1..100u8)
            .prop_map(|(x, y, w, h)| format!(r#"x="{x}" y="{y}" width="{w}" height="{h}""#)),
    ];
    let space = prop_oneof![Just("sRGB"), Just("linearRGB")];
    (kind, input.clone(), input, subregion, space, 0..6u8).prop_map(
        |((name, attributes), first, second, subregion, space, result)| {
            format!(
                r#"<{name} {attributes} in="{first}" in2="{second}" {subregion} color-interpolation-filters="{space}" result="r{result}"/>"#
            )
        },
    )
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    #[test]
    fn peak_covers_any_filter_graph(
        primitives in proptest::collection::vec(primitive(), 1..12),
        transform in prop_oneof![
            Just(String::new()),
            (-80..80i8, -80..80i8).prop_map(|(a, b)| format!("skewX({a}) rotate({b})")),
        ],
    ) {
        let body = format!(
            r#"<filter id="f">{}</filter><g transform="{transform}"><rect width="80" height="80" filter="url(#f)"/></g>"#,
            primitives.concat()
        );
        let (estimated, measured) = peaks(&svg(&body), 256, 256);
        prop_assert!(measured <= estimated + SLACK, "estimated {estimated}, measured {measured}: {body}");
    }
}
