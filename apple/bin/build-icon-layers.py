#!/usr/bin/env python3
"""Build the Made instrument-cluster icons' editable SVG layers; preserve Composer tuning.

Every product is one flight instrument behind the same machined bezel: Pilot is an
attitude indicator, Copilot a heading indicator, Walkie a signal meter, Drone a radar
scope, and Trigger a guarded push button. All layers share a 1024 px artboard centered
on (512, 512) and stay inside the watchOS circle. No raster image, filter, baked shadow,
or platform mask is embedded; lighting comes from Icon Composer materials. icon.json is
initialized only when absent so Composer edits survive.
"""

import argparse
import json
import math
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DESTINATION = ROOT / "Brand/Icons"
C = 512
WHITE = "#F4F6F9"
AMBER = "#FFB020"
GREEN = "#39E58C"


def n(value):
    return f'{round(value, 2):g}'


def polar(angle, radius):
    # Degrees clockwise from twelve o'clock.
    theta = math.radians(angle)
    return C + radius * math.sin(theta), C - radius * math.cos(theta)


def stops(values):
    result = []
    for value in values:
        offset, color = value[0], value[1]
        opacity = f' stop-opacity="{n(value[2])}"' if len(value) > 2 else ''
        result.append(f'<stop offset="{n(offset)}" stop-color="{color}"{opacity}/>')
    return ''.join(result)


def linear(name, values, x1=.5, y1=0, x2=.5, y2=1):
    return (f'<linearGradient id="{name}" x1="{n(x1)}" y1="{n(y1)}" x2="{n(x2)}" y2="{n(y2)}">'
            + stops(values) + '</linearGradient>')


def radial(name, values, cx=.5, cy=.5, r=.5):
    return f'<radialGradient id="{name}" cx="{n(cx)}" cy="{n(cy)}" r="{n(r)}">' + stops(values) + '</radialGradient>'


def attrs(fill, opacity=1):
    return f'fill="{fill}"' + (f' fill-opacity="{n(opacity)}"' if opacity != 1 else '')


def circle(radius, fill, cx=C, cy=C, opacity=1):
    return f'<circle cx="{n(cx)}" cy="{n(cy)}" r="{n(radius)}" {attrs(fill, opacity)}/>'


def ring(outer, inner, fill, opacity=1):
    def loop(r):
        return f'M{n(C - r)} {C}a{n(r)} {n(r)} 0 1 0 {n(2 * r)} 0a{n(r)} {n(r)} 0 1 0 {n(-2 * r)} 0Z'
    return f'<path fill-rule="evenodd" {attrs(fill, opacity)} d="{loop(outer)}{loop(inner)}"/>'


def rect(x, y, width, height, fill, radius=0, rotate=0, opacity=1):
    turn = f' transform="rotate({n(rotate)} {C} {C})"' if rotate else ''
    return (f'<rect x="{n(x)}" y="{n(y)}" width="{n(width)}" height="{n(height)}" rx="{n(radius)}" '
            f'{attrs(fill, opacity)}{turn}/>')


def tick(angle, outer, length, width, fill, opacity=1):
    return rect(C - width / 2, C - outer, width, length, fill, width / 2, angle, opacity)


def segment(start, end, outer, inner, fill, opacity=1):
    ax, ay = polar(start, outer)
    bx, by = polar(end, outer)
    cx, cy = polar(end, inner)
    dx, dy = polar(start, inner)
    return (f'<path {attrs(fill, opacity)} d="M{n(ax)} {n(ay)}A{outer} {outer} 0 0 1 {n(bx)} {n(by)}'
            f'L{n(cx)} {n(cy)}A{inner} {inner} 0 0 0 {n(dx)} {n(dy)}Z"/>')


def wedge(start, end, radius, fill, opacity=1):
    ax, ay = polar(start, radius)
    bx, by = polar(end, radius)
    return f'<path {attrs(fill, opacity)} d="M{C} {C}L{n(ax)} {n(ay)}A{radius} {radius} 0 0 1 {n(bx)} {n(by)}Z"/>'


def polygon(fill, points, rotate=0):
    turn = f' transform="rotate({n(rotate)} {C} {C})"' if rotate else ''
    return f'<polygon fill="{fill}" points="{points}"{turn}/>'


def svg(defs, parts):
    body = ['  <defs>' + ''.join(defs) + '</defs>'] if defs else []
    body += ['  ' + part for part in parts]
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" '
            'viewBox="0 0 1024 1024">\n' + '\n'.join(body) + '\n</svg>\n')


def layer(name, parts, *, defs=(), glass=True, mono="#DFE6F4", opacity=1):
    return {"name": name, "parts": parts, "defs": list(defs), "glass": glass, "mono": mono, "opacity": opacity}


def group(name, layers, *, translucency=0, shadow=.12, specular=True):
    # Authoring order is back to front; Composer serializes front to back.
    return {"name": name, "layers": layers, "translucency": translucency,
            "shadow": shadow, "specular": specular}


def housing(center="#23262D", edge="#06070A"):
    # Shared by all five icons: machined bezel, recessed lip, and matte dial face.
    bezel = layer('01 Bezel', [ring(404, 350, 'url(#metal)'), ring(352, 338, 'url(#lip)')],
                  defs=[linear('metal', [(0, '#FBFCFD'), (.22, '#C9CED6'), (.55, '#7E858F'), (1, '#2A2E34')]),
                        linear('lip', [(0, '#0E1013'), (1, '#8A919B')])], mono='#AEB6C2')
    face = layer('02 Dial face', [circle(340, 'url(#face)')],
                 defs=[radial('face', [(0, center), (1, edge)])], glass=False, mono='#1B1F28')
    return group('01 Housing', [bezel, face], shadow=.24)


def scale(count=60, major=5, outer=330):
    marks = []
    for index in range(count):
        if index % major == 0:
            marks.append(tick(index * 360 / count, outer, 34, 8, WHITE))
        else:
            marks.append(tick(index * 360 / count, outer, 18, 4, WHITE, .6))
    return marks


def crystal(number):
    # Soft diagonal sheen across the instrument crystal; the native glass adds the rim light.
    sheen = linear('sheen', [(0, '#FFFFFF', .3), (.4, '#FFFFFF', .05), (.58, '#FFFFFF', 0), (1, '#FFFFFF', 0)],
                   x1=.2, y1=0, x2=.72, y2=.86)
    return layer(f'{number:02d} Crystal', [circle(336, 'url(#sheen)')], defs=[sheen], mono=None)


def cockpit():
    tilt = -12
    turn = f'<g transform="rotate({tilt} {C} {C})">'
    sky = [turn + f'<path fill="url(#sky)" d="M232 {C}A280 280 0 0 1 792 {C}Z"/></g>']
    ground = [turn + f'<path fill="url(#ground)" d="M232 {C}A280 280 0 0 0 792 {C}Z"/></g>']
    ladder = [turn + rect(232, C - 5, 560, 10, WHITE)
              + ''.join(rect(C - width / 2, C + offset - 4, width, 8, WHITE, 4)
                        for offset, width in ((-150, 150), (-75, 84), (75, 84), (150, 150))) + '</g>']
    bank = [tick(angle, 332, 40 if angle % 30 == 0 else 24, 8 if angle % 30 == 0 else 5, WHITE)
            for angle in (-60, -45, -30, -20, -10, 0, 10, 20, 30, 45, 60)]
    pointer = [polygon(AMBER, f'{C},238 {C - 24},284 {C + 24},284')]
    reference = [rect(286, C - 12, 138, 24, 'url(#wing)', 7), rect(400, C - 12, 24, 58, 'url(#wing)', 7),
                 rect(600, C - 12, 138, 24, 'url(#wing)', 7), rect(600, C - 12, 24, 58, 'url(#wing)', 7),
                 circle(19, 'url(#wing)')]
    wing = linear('wing', [(0, '#FFD866'), (1, '#FF9500')])
    shading = [circle(280, 'url(#curve)')]
    curve = radial('curve', [(0, '#000000', 0), (.62, '#000000', 0), (1, '#000000', .6)])
    return [housing(),
            group('02 Attitude ball', [
                layer('03 Sky', sky, defs=[linear('sky', [(0, '#1C63D8'), (1, '#6FC3FF')])], glass=False, mono='#C9D4E6'),
                layer('04 Ground', ground, defs=[linear('ground', [(0, '#9A6A3A'), (1, '#3F2611')])], glass=False, mono='#4A5468'),
                layer('05 Horizon and pitch ladder', ladder, glass=False, mono='#FFFFFF'),
                layer('06 Ball shading', shading, defs=[curve], glass=False, mono=None)], specular=False, shadow=.2),
            group('03 Bank scale', [layer('07 Bank marks', bank, glass=False, mono='#E6EBF4'),
                                    layer('08 Bank pointer', pointer, mono='#FFFFFF')], shadow=.1),
            group('04 Aircraft reference', [layer('09 Aircraft reference', reference, defs=[wing], mono='#FFFFFF'),
                                            crystal(10)],
                  translucency=.1, shadow=.3)]


LETTERS = {
    0: 'M-20 28V-28L20 28V-28',
    90: 'M20 -28H-18V28H20M-18 0H12',
    180: 'M20 -18C20 -34 -20 -34 -20 -14C-20 2 20 -2 20 14C20 34 -20 34 -20 18',
    270: 'M-30 -28L-15 28L0 -10L15 28L30 -28',
}


def kneeboard():
    card = []
    for index in range(72):
        angle = index * 5
        if angle % 30 == 0:
            card.append(tick(angle, 330, 44, 9, WHITE))
        elif angle % 10 == 0:
            card.append(tick(angle, 330, 30, 6, WHITE))
        else:
            card.append(tick(angle, 330, 16, 4, WHITE, .6))
    letters = [f'<g transform="rotate({angle} {C} {C}) translate({C} 282) scale(1.3)">'
               f'<path fill="none" stroke="{WHITE}" stroke-width="10" stroke-linecap="round" '
               f'stroke-linejoin="round" d="{data}"/></g>' for angle, data in LETTERS.items()]
    bug = [polygon(AMBER, f'{C},228 {C - 24},272 {C + 24},272', rotate=40)]
    aircraft = [f'<path fill="url(#hull)" transform="translate({C} {C}) scale(5) translate(-100 -103)" '
                'd="M100 72l8 26 24 15v7l-24-7v14l9 7v5l-17-4-17 4v-5l9-7v-14l-24 7v-7l24-15z"/>']
    return [housing(),
            group('02 Compass card', [layer('03 Heading marks', card, glass=False, mono='#E6EBF4'),
                                      layer('04 Cardinal letters', letters, glass=False, mono='#FFFFFF')],
                  specular=False, shadow=.08),
            group('03 Heading bug', [layer('05 Heading bug', bug, mono='#FFFFFF')], shadow=.2),
            group('04 Aircraft', [layer('06 Aircraft', aircraft,
                                        defs=[linear('hull', [(0, '#FFFFFF'), (1, '#B9C0CB')])], mono='#FFFFFF'),
                                  crystal(7)],
                  translucency=.1, shadow=.3)]


def walkie():
    heights = (70, 150, 270, 120, 230, 90, 50)
    bars = [rect(C + (index - 3) * 62 - 18, C - height / 2, 36, height, 'url(#signal)', 18)
            for index, height in enumerate(heights)]
    glow = [rect(C + (index - 3) * 62 - 30, C - height / 2 - 12, 60, height + 24, AMBER, 30, opacity=.11)
            for index, height in enumerate(heights)]
    return [housing(),
            group('02 Frequency scale', [layer('03 Frequency marks', scale(), glass=False, mono='#E6EBF4')],
                  specular=False, shadow=.08),
            group('03 Signal glow', [layer('04 Signal glow', glow, glass=False, mono='#5B6578')],
                  specular=False, shadow=0),
            group('04 Signal bars', [layer('05 Signal bars', bars,
                                           defs=[linear('signal', [(0, '#FFE08A'), (.5, AMBER), (1, '#FF8A00')])],
                                           mono='#FFFFFF'), crystal(6)], translucency=.12, shadow=.3)]


def drone():
    rings = [ring(radius + 2.5, radius - 2.5, GREEN, .5) for radius in (100, 200, 300)]
    rings += [rect(C - 318, C - 2, 636, 4, GREEN, opacity=.4), rect(C - 2, C - 318, 4, 636, GREEN, opacity=.4)]
    slices = 16
    # Nested wedges accumulate toward the beam, so the trail fades without seams.
    sweep = [wedge(index * 4, slices * 4, 318, GREEN, .042) for index in range(slices)]
    beam = [rect(C - 4, C - 318, 8, 318, 'url(#beam)', 4, rotate=slices * 4)]
    ax, ay = polar(40, 196)
    bx, by = polar(292, 132)
    contacts = [circle(44, GREEN, ax, ay, .22), circle(22, 'url(#blip)', ax, ay),
                circle(26, GREEN, bx, by, .14), circle(13, GREEN, bx, by, .7)]
    return [housing('#0F2A1E', '#030806'),
            group('02 Range rings', [layer('03 Range rings', rings, glass=False, mono='#77839A'),
                                     layer('04 Bearing marks', scale(72, 6), glass=False, mono='#E6EBF4')],
                  specular=False, shadow=.06),
            group('03 Radar sweep', [layer('05 Sweep trail', sweep, glass=False, mono='#8E9AB0'),
                                     layer('06 Sweep beam', beam,
                                           defs=[linear('beam', [(0, '#D9FFE9'), (1, GREEN)])], glass=False, mono='#FFFFFF')],
                  specular=False, shadow=0),
            group('04 Contacts', [layer('07 Contacts', contacts,
                                        defs=[radial('blip', [(0, '#FFFFFF'), (.5, '#B4FFD6'), (1, GREEN)])], mono='#FFFFFF'),
                                  crystal(8)],
                  translucency=.1, shadow=.2)]


def trigger():
    guard = [segment(index * 30 + 4, index * 30 + 19, 316, 274, AMBER) for index in range(12)]
    collar = [ring(248, 204, 'url(#collar)'), ring(206, 196, 'url(#seat)')]
    button = [circle(198, 'url(#dome)'), ring(150, 142, '#FFFFFF', .2)]
    return [housing(),
            group('02 Guard ring', [layer('03 Hazard guard', guard, glass=False, mono='#8E9AB0')],
                  specular=False, shadow=.1),
            group('03 Button collar', [layer('04 Collar', collar,
                                             defs=[linear('collar', [(0, '#F4F6F9'), (.5, '#8C939D'), (1, '#33373E')]),
                                                   linear('seat', [(0, '#0B0C0E'), (1, '#5E656F')])], mono='#C3CAD6')],
                  shadow=.2),
            group('04 Push button', [layer('05 Button', button,
                                           defs=[radial('dome', [(0, '#FF9E90'), (.4, '#F23A2E'), (1, '#8A0D09')],
                                                        cx=.4, cy=.32, r=.72)], mono='#FFFFFF')],
                  translucency=.08, shadow=.34)]


DESIGNS = {"Pilot": cockpit, "Copilot": kneeboard, "Walkie": walkie, "Drone": drone, "Trigger": trigger}


def color_value(hex_color):
    rgb = [int(hex_color[i:i+2], 16) / 255 for i in (1, 3, 5)]
    return 'srgb:' + ','.join(f'{v:.5f}' for v in [*rgb, 1])


def composer_document(groups):
    result = []
    for definition in reversed(groups):
        layers = []
        for item in reversed(definition['layers']):
            entry = {"name": item['name'], "image-name": item['name'] + '.svg',
                     "fill": "none", "glass": item['glass'], "opacity": item['opacity']}
            if item['mono']:
                # Translucent shading layers keep their own alpha in the monochrome appearance.
                entry["fill-specializations"] = [{"appearance": "tinted", "value": {"solid": color_value(item['mono'])}}]
            layers.append(entry)
        result.append({"name": definition['name'], "layers": layers, "specular": definition['specular'],
                       "shadow": {"kind": "neutral", "opacity": definition['shadow']},
                       "translucency": {"enabled": definition['translucency'] > 0, "value": definition['translucency']}})
    return {"fill-specializations": [
                {"value": {"linear-gradient": [color_value('#454B55'), color_value('#16181C')],
                           "orientation": {"start": {"x": .5, "y": 0}, "stop": {"x": .5, "y": 1}}}},
                {"appearance": "dark", "value": {"linear-gradient": [color_value('#23262C'), color_value('#060708')],
                                                  "orientation": {"start": {"x": .5, "y": 0}, "stop": {"x": .5, "y": 1}}}},
                {"appearance": "tinted", "value": {"solid": color_value('#1E222B')}}],
            "groups": result, "supported-platforms": {"squares": "shared", "circles": ["watchOS"]}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='Check generated SVGs without modifying files')
    args = parser.parse_args()
    count = 0
    for name, factory in DESIGNS.items():
        bundle = DESTINATION / f'{name}.icon'
        groups = factory()
        for definition in groups:
            for item in definition['layers']:
                output = bundle / 'Assets' / (item['name'] + '.svg')
                expected = svg(item['defs'], item['parts'])
                if args.check:
                    if not output.is_file() or output.read_text() != expected:
                        raise SystemExit(f'Generated layer differs: {output.relative_to(ROOT)}')
                else:
                    output.parent.mkdir(parents=True, exist_ok=True)
                    output.write_text(expected)
                count += 1
        configuration = bundle / 'icon.json'
        if not configuration.exists():
            if args.check:
                raise SystemExit(f'Missing Composer document: {configuration}')
            configuration.write_text(json.dumps(composer_document(groups), indent=2) + '\n')
        document = json.loads(configuration.read_text())
        if not 1 <= len(document['groups']) <= 4:
            raise SystemExit(f'Composer requires 1–4 groups: {configuration}')
        expected_names = {item['name'] + '.svg' for group in groups for item in group['layers']}
        actual_names = set()
        for definition in document['groups']:
            for item in definition['layers']:
                if item.get('image-name'):
                    actual_names.add(item['image-name'])
                actual_names.update(value['value'] for value in item.get('image-name-specializations', [])
                                    if value.get('value'))
        if actual_names != expected_names:
            raise SystemExit(f'Composer layer references differ: {configuration}')
        for image_name in actual_names:
            if Path(image_name).name != image_name or not (bundle / 'Assets' / image_name).is_file():
                raise SystemExit(f'Invalid Composer image reference: {image_name}')
    print(f'{"Checked" if args.check else "Generated"} {count} SVG layers in {len(DESIGNS)} Icon Composer documents')


if __name__ == '__main__':
    main()
