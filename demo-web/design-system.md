# Visual Design System: Precision Engineering Web Forms

## 1. Design philosophy

**Soviet Engineering Blueprint × Japanese Hi-Fi Instrumentation** design system for interactive web forms, configuration interfaces, administrative consoles, and data-entry workflows.

A web form should resemble an interactive engineering specification sheet or a precision instrument configuration panel rather than a conventional collection of input fields.

The design combines two complementary engineering traditions:

- **Soviet engineering drafting:** structural organization, dimensional precision, technical typography, field boundaries, tabular layouts, reference identifiers, and annotations.
- **Japanese Hi-Fi instrumentation:** input mechanisms, selector switches, rotary controls, calibrated adjustments, operational feedback, and state indicators.

The interface should communicate that entering information is an act of precisely configuring a system.

**The form is drafted. The controls are engineered. The feedback is operational.**

## 2. Color system

### Structural palette

| Token | Color | Application |
|---|---|---|
| Canvas | `#FFFFFF` | Primary background |
| Engineering blue | `#003B8E` | Labels, borders, primary actions |
| Drafting blue | `#3869A6` | Secondary text, annotations |
| Instrument blue | `#1659AA` | Active input controls |
| Construction blue | `#DCE6F2` | Dividers, grids, auxiliary geometry |
| Inactive blue | `#A9BED8` | Disabled controls and inactive indicators |
| Pale drafting blue | `#F2F6FB` | Read-only fields and selected rows |

### Operational palette

| State | Color | Hex |
|---|---|---|
| Valid / accepted | Emerald green | `#008A60` |
| Processing / validating | Fluorescent cyan | `#007F96` |
| Warning / attention | Amber | `#C48A16` |
| Invalid / rejected | Ruby red | `#C52E38` |

Operational colors must be restricted to validation feedback, status indicators, and meaningful state transitions.

Do not color an entire input field green or red. Prefer a compact status lamp, a localized border treatment, and an adjacent technical annotation.

The dominant visual identity must remain blue on white.

## 3. Form architecture

Structure forms as engineering specification documents composed of numbered functional sections.

For example:

```text
01 — GENERAL PARAMETERS
02 — OPERATIONAL CONFIGURATION
03 — RESOURCE LIMITS
04 — ACCESS CONTROL
05 — REVIEW & EXECUTION
```

Each section should have:

- A rectangular drawing frame.
- A compact section identifier.
- An uppercase functional heading.
- Precisely aligned field labels and input controls.
- Optional technical annotations.
- A section-level validation indicator where appropriate.

Avoid placing every individual field inside a separate card. Group related fields according to their functional relationships.

### Layout principles

- Base spacing unit: 4 px.
- Standard field height: 36–40 px.
- Compact field height: 32 px.
- Section padding: 16–24 px.
- Vertical field spacing: 12–16 px.
- Primary border thickness: 1–1.5 px.
- Auxiliary line thickness: 0.5–1 px.
- Perfectly square corners throughout.

Prefer aligned label–value rows for dense engineering configuration forms.

For longer textual inputs and narrow viewports, position labels above their controls.

Use whitespace and structural dividers instead of decorative backgrounds.

## 4. Typography

Typography should resemble engineering lettering and precisely printed instrument markings.

| Application | Recommended typography |
|---|---|
| Form title | DIN, GOST-inspired drafting font |
| Section heading | DIN Condensed |
| Field label | DIN 1451, Inter |
| Input value | IBM Plex Mono or Inter, depending on content |
| Numerical input | IBM Plex Mono |
| Measurement units | IBM Plex Mono |
| Technical annotation | IBM Plex Mono |
| Validation message | DIN, Inter |
| Instrument display | DSEG7, DSEG14 |

Use uppercase lettering for compact technical labels and section headings.

Use conventional sentence case for longer instructions, descriptions, and validation messages.

Preserve natural typography for personal names, addresses, and free-form text.

Numerical values, identifiers, timestamps, IP addresses, and configuration parameters should use tabular or monospaced typography.

## 5. Input components

### Text input

A text field should resemble an editable parameter compartment within an engineering document.

- White background.
- Thin engineering-blue rectangular border.
- No corner rounding.
- Precisely aligned internal text.
- Consistent horizontal padding.
- Optional field identifier.
- Optional integrated validation indicator.
- Clearly visible insertion cursor.

Interaction states:

- Default: thin engineering-blue outline.
- Hover: increased outline intensity.
- Focused: stronger blue outline and visible focus indicator.
- Modified: optional small change marker.
- Valid: compact green indicator when validation is meaningful.
- Invalid: localized red indicator and explicit error message.
- Read-only: pale drafting-blue background.
- Disabled: subdued geometry and typography.

Avoid floating labels and animated placeholder transformations.

Labels should remain permanently visible.

### Numerical input

Numerical fields should resemble precision instrument settings.

- Monospaced, tabular digits.
- Right-aligned values.
- Clearly separated measurement units.
- Explicit decimal precision where meaningful.
- Optional increment and decrement controls.
- Clearly identified minimum and maximum values.
- Optional calibrated range indicator.

Example:

```text
TIMEOUT           [    15000 │ ms ]
CONCURRENCY       [      100 │    ]
MEMORY LIMIT      [      512 │ MB ]
SAMPLING RATE     [     10.0 │ Hz ]
```

Measurement units must remain visually distinct from editable values.

Do not use segmented digital typography for editable text when doing so reduces readability. Reserve it primarily for derived measurements and read-only instrument displays.

### Dropdown selector

Inspired by electronic input selectors and operating-mode switches.

- Rectangular enclosure.
- Engineering-blue outline.
- Geometrically constructed disclosure indicator.
- Precisely aligned option labels.
- Thin dividers between options.
- Inverted blue-and-white selected state.
- Optional technical description for complex options.

The expanded menu should resemble a technical parameter table.

Avoid shadows, floating glass surfaces, and rounded menu containers.

### Radio group

Represent mutually exclusive options as mechanical selector switches.

For small option sets, prefer horizontally aligned rectangular selection buttons.

```text
OPERATING MODE

┌───────────┬───────────┬───────────┐
│ AUTOMATIC │  MANUAL   │  STANDBY  │
└───────────┴───────────┴───────────┘
```

The selected option should use engineering-blue inversion or a clearly visible position indicator.

For longer option descriptions, use vertically aligned conventional radio controls.

### Checkbox

Use a precisely drafted square enclosure with a thin blue checkmark.

- Square geometry.
- Consistent alignment with labels.
- Blue fill or blue checkmark when selected.
- Horizontal line for indeterminate state.
- Subdued geometry when disabled.

Selection must remain visually distinct from operational health.

A selected checkbox is not inherently a green or successful state.

### Binary toggle

Replace conventional pill-shaped switches with instrument-style rocker switches or paired rectangular positions.

Examples:

```text
[ ON  │ OFF ]

[ ENABLED │ DISABLED ]

[ LOCAL │ REMOTE ]
```

The active position should be unambiguous.

Use blue-and-white inversion for selection and reserve green indicators for actual operational readiness or confirmed execution.

### Range slider

Inspired by calibrated linear faders found on Japanese graphic equalizers.

- Thin horizontal or vertical track.
- Rectangular slider handle.
- Major and minor calibration marks.
- Explicit endpoint values.
- Numerical display of the current setting.
- Optional threshold markers.

Provide a corresponding numerical input whenever precise adjustment is necessary.

Use sliders for bounded, continuous or stepped parameters, not arbitrary identifiers or unbounded quantities.

### Rotary control

Inspired by amplifier gain controls and precision attenuators.

- Perfectly circular vector outline.
- Radial calibration scale.
- Thin position marker.
- Explicit angular limits.
- Optional discrete detents.
- Adjacent numerical display.

Rotary controls should be reserved for parameters where continuous or stepped adjustment is meaningful.

Examples include gain, sensitivity, sampling frequency, capacity limits, and simulation speed.

Always provide an accessible keyboard interaction and, where appropriate, a direct numerical input alternative.

### Date and time input

Represent dates and timestamps as technical parameter fields.

- Consistent numerical formatting.
- Clearly identified date format.
- Explicit timezone where relevant.
- Square calendar geometry.
- Fine blue grid lines.
- Selected date represented through blue inversion.

Prefer ISO 8601 formatting for engineering and system configuration interfaces.

### Multiline input

A multiline text field should resemble a technical annotation compartment.

- Rectangular blue outline.
- White canvas.
- Consistent internal padding.
- Optional line numbering for structured technical content.
- Optional character or byte counter.
- Clearly visible scroll and resize controls.

For JSON, YAML, SQL, or configuration expressions, use a monospaced editor with restrained syntax highlighting and auxiliary line numbers.

Do not introduce unnecessary notebook-paper textures or decorative ruled backgrounds.

### File upload

Represent file attachment as a document registration operation.

Display relevant metadata:

- Filename.
- File type.
- Size.
- Upload progress.
- Validation status.
- Remove or replace action.

Use a rectangular segmented progress meter inspired by Hi-Fi level indicators.

Avoid oversized decorative drag-and-drop illustrations.

## 6. Field anatomy

A complete input component may contain the following elements:

```text
FIELD LABEL                              FIELD ID

┌───────────────────────────────────────────────┐
│ Editable parameter value                   ■  │
└───────────────────────────────────────────────┘

Technical annotation or validation message
```

A dense numerical parameter row may instead use:

```text
FIELD LABEL     [ NUMERICAL VALUE │ UNIT ]     STATUS
```

The structure of a field should remain stable during editing and validation.

Do not introduce layout shifts when status indicators change or validation messages appear.

Field identifiers should be used only when they contribute to traceability, documentation, support, or cross-referencing.

## 7. Validation and operational feedback

Validation should resemble the diagnostic feedback of precision electronic equipment.

| State | Indicator | Meaning |
|---|---|---|
| Unmodified | Inactive blue | Not yet edited or evaluated |
| Editing | Engineering blue | Input currently being modified |
| Validating | Cyan | Validation in progress |
| Valid | Emerald green | Value accepted |
| Warning | Amber | Value accepted with qualifications |
| Invalid | Ruby red | Value rejected |
| Read-only | Muted blue | Value cannot be modified |

Use small square or rectangular status lamps rather than oversized badges.

Validation messages should be concise, precise, and actionable.

Examples:

- `VALUE ACCEPTED`
- `VALIDATING IDENTIFIER`
- `APPROACHING CONFIGURED LIMIT`
- `VALUE EXCEEDS MAXIMUM OF 1000`
- `IDENTIFIER ALREADY EXISTS`
- `REQUIRED PARAMETER`

Do not communicate errors exclusively through color. Include an explicit explanation and associate it programmatically with the relevant input.

Validate at appropriate interaction points. Avoid displaying errors prematurely while the user is still entering a value.

## 8. Buttons and execution controls

Buttons should resemble precisely drafted mechanical instrument controls.

### Primary action

- Solid engineering-blue background.
- White uppercase label.
- Square geometry.
- No shadow or gradient.
- Clear focus and pressed states.

Examples:

`APPLY CONFIGURATION`

`CREATE RESOURCE`

`SUBMIT SPECIFICATION`

### Secondary action

- White background.
- Thin engineering-blue border.
- Blue label.

Examples:

`PREVIEW`

`VALIDATE`

`CANCEL`

### Destructive action

Use the standard structural button geometry with a localized red indicator or red label.

Reserve stronger red treatments for genuinely destructive or irreversible operations.

### Execution semantics

Distinguish between:

- **VALIDATE:** verify the specification without executing changes.
- **PREVIEW:** show the anticipated result.
- **APPLY:** execute changes without necessarily leaving the form.
- **SAVE:** persist the current specification.
- **RESET:** restore a defined initial or default state.
- **CANCEL:** abandon the current editing operation.

Use confirmation only where the consequences justify it.

## 9. Progress instrumentation

Represent asynchronous form operations using segmented progress meters and compact numerical counters.

Suitable operations include:

- Configuration validation.
- File upload.
- Resource provisioning.
- Deployment.
- Transaction submission.
- Batch processing.

Example:

```text
RESOURCE PROVISIONING

■■■■■■■■■■■■■■□□□□□□   70%

STATUS: CONFIGURING RESOURCES
```

Use actual measurable progress when available.

For indeterminate operations, display an explicit processing state rather than an invented completion percentage.

Do not use decorative animations that imply progress when none can be measured.

## 10. Form status and identification block

For complex configuration forms, introduce a compact specification block inspired by Soviet engineering drawing title blocks (основная надпись).

Possible fields:

| Field | Value |
|---|---|
| DESIGNATION | CFG-0104 |
| SPECIFICATION | SERVICE CONFIGURATION |
| REVISION | 03 |
| ENVIRONMENT | PRODUCTION |
| STATE | MODIFIED |
| VALIDATION | PASSED |

The block may appear at the bottom of a form or within a dedicated structural header.

Only include metadata that represents real application information.

The Session indicator uses amber for **Redirecting** and **Verifying**, and
emerald green for **Signed in**. **Signed out** uses inactive blue. A sign-in or
session failure shows **Signed out** in ruby red. The Session cell keeps a
steady width as its label changes. **Sign in with GitHub** and **Sign out** share
the primary button style and size.

Form-level status indicators may summarize:

- Number of modified parameters.
- Number of validation errors.
- Number of warnings.
- Unsaved changes.
- Submission state.
- Last saved revision.

These indicators should resemble an instrument diagnostic panel, not a gamified completion score.

## 11. Advanced form structures

### Multi-step forms

Represent complex workflows as sequential engineering specification sections.

```text
01 IDENTIFICATION ── 02 CONFIGURATION ── 03 REVIEW
```

Use rectangular step markers, thin connecting lines, explicit section numbers, and compact completion indicators.

Avoid oversized circular step indicators and decorative progress illustrations.

### Repeating parameter groups

Use technical tables for collections of structured values, such as:

- HTTP headers.
- Environment variables.
- Access grants.
- Routing rules.
- Resource definitions.
- Threshold configurations.

Rows should maintain consistent field alignment and clearly identified add, remove, and reorder actions.

### Conditional fields

Reveal dependent parameters within clearly bounded subordinate sections.

Use indentation, fine structural connecting lines, or numbered subsections to communicate dependencies.

Avoid excessive animation and deeply nested card structures.

### Read-only derived values

Present computed values using numerical instrument displays, counters, or calibrated meters.

Examples:

- Estimated monthly cost.
- Calculated throughput.
- Remaining capacity.
- Effective concurrency.
- Predicted resource utilization.

Clearly distinguish computed output from editable input.

## 12. Motion and interaction

Interactions should evoke the deliberate behavior of mechanical and electronic precision controls.

- Button press: immediate inversion or mechanical state transition.
- Selector adjustment: direct movement between discrete positions.
- Slider adjustment: continuous calibrated movement.
- Rotary adjustment: controlled rotation with optional detents.
- Validation: immediate indicator transition when the result becomes available.
- Numerical updates: stable digit positioning.
- Section expansion: brief, restrained geometric transition.
- Submission: explicit processing and completion states.

Recommended transition duration: 60–150 ms for ordinary interaction feedback.

Avoid elastic effects, bounce, hover scaling, decorative blinking, and animated gradients.

Support reduced-motion preferences.

## 13. Accessibility and responsive behavior

Preserve modern web usability without compromising the engineering aesthetic.

- Use semantic HTML form elements.
- Associate every input with a visible label.
- Support keyboard navigation and logical tab order.
- Maintain clearly visible focus indicators.
- Expose validation states to assistive technologies.
- Meet WCAG contrast requirements.
- Provide adequately sized interactive targets.
- Never rely exclusively on color, position, or animation.
- Provide direct input alternatives to custom rotary and slider controls.
- Preserve entered data when validation fails.
- Distinguish read-only and disabled states semantically.

On smaller screens, rearrange complete parameter groups into a single-column layout.

Do not proportionally shrink the entire engineering drawing until controls and annotations become unreadable.

## 14. Implementation principles

Prefer native browser technologies:

- Semantic HTML for form structure and controls.
- CSS Grid for aligned parameter layouts.
- CSS custom properties for color, spacing, and typography tokens.
- SVG for calibration scales, instrument geometry, and status diagrams.
- Native form validation supplemented by domain-specific validation.
- Accessible custom controls only where native components are insufficient.

Use SVG primarily for visual instrumentation, not as a replacement for accessible HTML form elements.

## 15. Design restrictions

Strictly avoid:

- Rounded input fields.
- Pill-shaped switches.
- Floating labels.
- Gradients and shadows.
- Glassmorphism and neumorphism.
- Photorealistic metallic textures.
- Excessive skeuomorphism.
- Decorative neon illumination.
- Oversized form cards.
- Arbitrary icons and pseudo-technical markings.
- Unnecessary status badges.
- Excessive capitalization of instructional text.
- Generic modern SaaS form styling.

## 16. Overall impression

The finished web form should resemble a precision engineering specification that can be directly edited, validated, and executed.

Its structural composition should evoke Soviet technical documentation. Its controls should evoke premium Japanese electronic instrumentation. Its behavior should satisfy contemporary expectations of accessibility, responsiveness, and usability.

**Every field is a parameter.  
Every control has a defined operating range.  
Every indicator communicates a meaningful state.  
Every action has an explicit operational consequence.**

Every pixel should appear deliberately calculated rather than casually decorated.
