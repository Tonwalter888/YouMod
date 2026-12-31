#!/bin/bash
python3 /home/water/YouMod/tools/add-loc-225-pipcaptions.py
echo '=== thai sample ==='
grep -A1 'PIP_CAPTIONS\|FAKE_BRIGHTNESS' '/home/water/YouMod/layout/Library/Application Support/YouMod.bundle/th.lproj/Localizable.strings' | head -14
echo '=== english sample (de.lproj) ==='
grep -A1 'PIP_CAPTIONS\|FAKE_BRIGHTNESS' '/home/water/YouMod/layout/Library/Application Support/YouMod.bundle/de.lproj/Localizable.strings' | head -14
