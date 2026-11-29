# Style-C Duel — paste-ready cinematic prompt

Target: text-to-video generator (Sora / Veo / Kling class). Single prompt field.
Duration target 20s at 24fps.

---

## MASTER PROMPT — paste this block

```
A cinematic martial-arts duel between two identical featureless grey mannequins, shot on 35mm anamorphic, 24fps, shallow depth of field.

SETTING: An infinite matte-grey plane with faint grid seams and a soft horizonless void, lit like a photographic cyclorama. Subtle floor reflection. Slow-drifting dust motes catch the key light. Off in the deep background, out of focus, a third figure with spiky white hair and a dark plaid shirt stands perfectly still, watching.

SUBJECTS: Two 1.8-metre humanoid mannequins built from smooth untextured light-grey plastic — faceted cylindrical limbs, rounded beveled cube heads, no faces, no eyes, no mouth. Visible casting seams at every joint. Scuffed knees and knuckles from long use; a faint dusting of grey powder on the shoulders. They are physically identical except for one detail: a thin red thread tied around the left wrist of the nearer one, and a small chipped notch on the right shoulder of the far one.

Because neither has a face, all emotion must read through silhouette, posture and timing — the set of a shoulder, the angle of a head, the hesitation before a step.

CHOREOGRAPHY, in four beats:
(1) They circle each other at three metres, weight low, hands open, heads tracking. The circling is patient and predatory — unhurried, testing.
(2) A sudden exchange: three strikes in under half a second — a lead jab slipping past a raised forearm, a low roundhouse that the other steps inside of, a snapping elbow that connects flush against the ribs. Contact is real and heavy. On each impact, a small puff of dust bursts from the floor and the striking limb visibly recoils.
(3) They clinch, torso to torso, and the nearer one converts it into a shoulder throw. The thrown body leaves the ground completely, rotates through the air, and slams down flat onto the plane, sending a wide low ring of dust outward across the grid.
(4) The thrower steps in for a finishing blow and the fallen one sweeps its legs out from under it. The thrower falls, catches itself on one hand, and both come up into a frozen guard — heads lowered, breathing hard, still.

CAMERA: Handheld with a slow organic drift, never locked off. Opens wide, pushes to a 50mm waist-up during the strike exchange, whip-pans to follow the throw, then cranes down low for the floor-level sweep. Two speed ramps: real-time into the three strikes, then a hard drop to 20% speed as the thrown body rotates through the air, then back to real time on the landing. Anamorphic lens flares streak horizontally off the rim light.

LIGHT: One large overhead softbox as key, giving soft top-down falloff. A hard cool-blue rim from behind-left separates the silhouettes from the grey void. Weak warm bounce from the floor fills the shadow side. High contrast, deep blacks, desaturated palette — cold grey and blue with the single red thread as the only warm note.

PHYSICS: Real weight and momentum throughout — no floaty wirework. Feet plant and pivot. Dust lifts on every footfall. The plastic scuffs audibly on hard contact. Limbs follow through and settle rather than stopping dead.

AUDIO: No music. Only the sounds of the fight — the scuff of plastic soles, the flat crack of impact, the rush of displaced air on the throw, the heavy slam of the landing, and then near-total silence as the dust settles and both figures hold their guard.

MOOD: Choreographed, brutal, and completely wordless. Two anonymous fighters who have done this a thousand times.
```

---

## Optional 8-shot breakdown

| # | Beat | Camera | Time |
|---|------|--------|------|
| 1 | Establishing — two dummies, void, spectator deep background | 35mm wide, slow push | 0.0–2.5s |
| 2 | Circling, feet shuffling dust, heads tracking | 50mm waist-up, handheld drift | 2.5–5.0s |
| 3 | First strike exchange, three hits in half a second | 35mm, whip pan | 5.0–7.0s |
| 4 | Elbow connects — dust burst, recoil | 85mm tight on contact | 7.0–8.5s |
| 5 | Clinch, shoulder throw begins | 35mm, cranes up | 8.5–10.5s |
| 6 | Thrown body rotates through air, 20% speed | 50mm, slow orbit | 10.5–14.0s |
| 7 | Floor slam — wide dust ring across the grid | Low 24mm, floor level | 14.0–16.5s |
| 8 | Leg sweep, both rise to frozen guard, dust settles | 50mm, slow pull back | 16.5–20.0s |

---

## Notes on fidelity to the rigs

The real `Rig_A` and `Rig_B` are R15 dummies: 16 parts, 15 joints, rounded beveled cube
head, blocky torso, cylindrical limbs — as seen in Studio at 21:00. There are no fingers
and no facial geometry, which is why the prompt leans on silhouette and timing rather
than expression. The third figure matches the plaid-shirt avatar standing off-camera.

The red thread and the chipped shoulder are **additions** — the real dummies are identical.
They exist so a video model can tell the two apart across cuts. Remove both sentences if
you want them literally indistinguishable.
