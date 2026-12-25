#!/bin/sh
set -e
for f in *.py; do echo "$f"; done
grep -n 'test_' test_math.py
