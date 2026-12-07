# Auto Place Silkscreen
Iterates through each components' silkscreen reference designator and tries to place it. It will not place over pads, component bodies, or other silkscreen. It will also not place off the board edge. The silkscreen size and width are automatically adjusted depending on the component size. If it can't find a placement, it will try reducing the size. I generally see ~95% placement on boards that aren't dense and ~80% placement on really dense boards (x86).
![Example](example.gif)

This script should be a good start for placement, but fine tuning will definitely need to be done after running.

## How to Run
1. Run script from pcb layout. If you want to only place selected components' silkscreen, then select these components (not designators) before running the script.
2. A GUI will open. Select options and run. Hover over any setting to see what it does.
3. Any unplaced silkscreen is handled according to "Failed Placement Options" and listed in the Messages panel as `Not placed: <designator>`.
4. A popup message box will appear on completion saying how many components were placed and what percentage were placed.
5. **Not happy with the result? Press Ctrl+Z once** to undo the whole run.

![GUI Screenshot](GUI_Example.png)

Note: May take a long time to run depending on board size, board density, & speed of computer. It took my PC 15 seconds to place 230 components and about 15 minutes to place 3000 components on a much more dense board. My PC is relatively fast, so your mileage may vary. I would recommend trying to run on selected components first and select a smaller subset to see functionality.

To stop a run early: Ctrl + Pause/Break.

## Settings
Settings are saved between runs in `AutoPlaceSilkscreen.ini` in Altium's application data folder.

| Setting | What it does |
| --- | --- |
| **Filter Options** | *Place Entire Board* places every visible designator. *Place Selected* only places designators of the components you selected before running. |
| **Failed Placement Options** | What happens to designators that still have no spot at the end. *Center Over Components* puts them in the middle of their component. *Hide Designator* centers them and turns the designator display off. *Restore Original Position* puts them back exactly where they were before the run. |
| **Allow Silk Under Specified Components** | Designators of components whose body the silkscreen may overlap (one per line or comma separated), e.g. shields or large connectors. Their pads are still avoided. |
| **Component Outline Layer** | Which components the designators must stay off (their outline is the component's bounding box without designator and comment).<br>*&lt;Any component&gt;* (default): every component on the same side. Also covers parts without a 3D body, so nothing ends up under a relay, connector, etc.<br>*&lt;3D bodies on any layer&gt;*: only components that have a 3D body. Works for both sides, even when top and bottom bodies sit on a pair of mechanical layers.<br>*A mechanical layer*: only components with a body on that one layer. |
| **Avoid VIAs** | Treat vias as obstacles. Turn it off if your vias are tented and silkscreen over them is fine. |
| **Rotation Strategy** | How each designator is turned. Text is always readable: 0° or 90° on the top side, 0° or 270° on the bottom side (mirrored text).<br>*Component Rotation*: horizontal for parts at 0/180°, vertical for parts at 90/270°.<br>*Horizontal Rotation*: always horizontal.<br>*Along Side*: vertical when placed left/right of the part, horizontal above/below.<br>*Along Axel*: along the longer side of the part.<br>*Along Pins*: along the longest row of pads.<br>*KLC Style*: like the KiCad library convention, decided from where the other pads sit relative to pin 1. |
| **Try Altered Rotation** | If a designator does not fit, also try it turned 90° from what the strategy chose. |
| **Units** | Fixed Size, Fixed Width and Position Delta take a plain number in **mm** (e.g. `0.8`), or a number with a unit (e.g. `30mil`). A comma works as the decimal point. If a value can't be read, the run stops with a message. |
| **Fixed Size** | Use this text height for every designator. Off: height scales with the component (30–82 mil) and shrinks in 5 mil steps down to 25 mil when space is tight. |
| **Fixed Width** | Use this stroke width for every designator. Off: the width is 1/5 of the text height. |
| **Position** | Positions around the component that may be used. When several are free, the one higher in the list wins. |
| **Position Delta** | Gap between the component and the designator. |
| **Run 2nd Pass** | For designators still unplaced, search up to 100 mil around every position in both rotations and take the closest free spot. |
| **Avoid Ambiguous Spots** | Reject spots that are closer to another component than to the designator's own component, so readers don't pair the label with the wrong part. The 2nd pass still uses such a spot as a last resort. Components in the "Allow Silk Under" list are ignored for this check. |
| **Use Clearance Rules** | Keep the board's silkscreen clearances. The largest enabled value of each rule kind is used for every object:<br>*Silk To Solder Mask Clearance*: gap from each pad, measured from the solder mask opening (the pad plus the largest *Solder Mask Expansion*).<br>*Silk To Silk Clearance*: gap to all other silkscreen. Designators may no longer overlap each other.<br>The values used are listed in the Messages panel. Off: the old fixed values, 1 mil around pads and up to 4 mil overlap between designators. |
| **Unhide All Designators** | Before placing, turn hidden designators back on (within the filter) so ones hidden by an earlier run are placed too. Designators that stay hidden are skipped and not counted. |

## How placement works
1. Every designator in scope is parked 1 inch outside the board's lower-left corner.
2. **1st pass**, smallest components first (parts in dense clusters have the fewest spots, so they choose first). For each enabled position the script searches a ±10 mil grid, starting with the largest text size, then shrinks the text until something fits.
3. **Retry**: squarish parts are tried turned 90°. Then everything left is searched on a wider ±40 mil grid.
4. **2nd pass** (optional): ±100 mil grid in both rotations, as described above.
5. Failed designators are handled per *Failed Placement Options*.

Instead of taking the first free spot, every free spot found is scored and the best one is used. Lower scores win, and they come from:
- distance from the ideal position
- a small penalty for positions further down the Position list
- a penalty for each other silkscreen text within 10 mil (crowding)
- ambiguity: rejected in the 1st pass and retry, heavily penalized in the 2nd pass

The search stops as soon as no spot further out can beat the best one, so this costs little extra time.

## Undo (Ctrl+Z)
The whole run is a single undo step. Before a designator or its component is changed for the first time, its original state is recorded. Trial moves during the search are not recorded, for speed. That is safe because Ctrl+Z goes back to the first recorded state of each object.

## Performance notes
- **Obstacle caching**: obstacles (pads, tracks, arcs, vias, component bodies, other silkscreen) near each component are collected once with a single set of spatial queries. Every candidate position is then tested with pure in-memory rectangle math.
- **Base-position reuse**: the designator is only physically moved once per position/size/rotation; the offset grid is tested by translating the cached rectangle.
- Messages panel and progress bar updates are throttled (every 10 components).
- The pad-based rotation strategies (*Along Pins*, *KLC Style*) compute the pad layout with math in the component's own frame and cache it per footprint and board side. The component is no longer rotated back and forth on the board.
- **Non-rectangular boards**: candidate positions are checked against the actual board outline polygon.

## Things to try in future
- Apply clearance rules per object (rule scopes, per-pad solder mask expansion) instead of the largest value for everything
- Only allow 2 silk designators close to eachother if they are perpendicular to eachother
- Use the real component body / courtyard shape instead of its bounding box
- Rip-up and retry: move an already placed neighbor to make room for a failed designator
- A Cancel button instead of Ctrl + Pause/Break

## Potential Issues
- Component bodies are treated as the whole component's bounding box, so oddly shaped parts block more space than they really use.
- Tested on a limited number of boards; issues may crop up with wider testing.

### Useful Links
- Zoom help: https://www.altium.com/documentation/18.0/display/ADES/PCB_Cmd-Zoom((Zoom))_AD
- Unit conversion functions and more: https://techdocs.altium.com/display/SCRT/PCB+API+Constants+and+Functions#General%20Functions
