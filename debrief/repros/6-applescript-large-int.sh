#!/usr/bin/env bash
set -euo pipefail
osascript -e 'set a to 536870911' -e 'set b to 536870912' -e 'return {class of a, a as text, class of b, b as text}'
