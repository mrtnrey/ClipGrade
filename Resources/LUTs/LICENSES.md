# Where the built-in LUTs come from

ClipGrade ships no DJI LUT files. DJI's website terms reserve all rights to them, so they may not
be passed on. They are a free download for your own use at <https://www.dji.com/lut>; add them with
Grade ▸ Import LUT….

| Files | Source | Licence |
|---|---|---|
| `DCinelike_to_Rec709`, `Look_*` | ClipGrade, `Tools/make_luts.py` | AGPL-3.0-or-later |
| `DLog_to_Rec709`, `DLog_DGamut_to_Rec709` | ClipGrade, `Tools/make_luts.py`, using the formulas in DJI's *White Paper on D-Log and D-Gamut* (2017) | AGPL-3.0-or-later |
| `DLogM_to_Rec709` | ClipGrade, `Tools/make_luts.py`, using the D-Log M curve and matrix from [camera-log](https://github.com/kiing-dom/camera-log) | AGPL-3.0-or-later; constants MIT, notice below |
| `Blockbuster_*` | [D-Cinelike and Normal Blockbuster LUTs](https://github.com/IRCGraphic/D-Cinelike-and-Normal-Blockbuster-LUTs) by DJI ISAAC RC / IRCGraphic, commit `1e210c0ee8`. Changed: renamed, comments added, and reduced from 65 to 33 points per side by keeping every second point | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) |

DJI publishes no D-Log M curve. camera-log's constants are a fit measured from DJI's own LUT, so
treat `DLogM_to_Rec709` as a close match, not an official conversion.

DJI, Mavic, Zenmuse and the other product names are trademarks of DJI, used here only to say which
footage a LUT is for. ClipGrade is not affiliated with DJI.

## camera-log

    MIT License

    Copyright (c) 2026 Luttie (https://luttie.app)

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.
