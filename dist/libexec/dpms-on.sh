#!/bin/sh
PATH=/usr/local/bin:/usr/bin:/bin; export PATH
exec hyprctl dispatch "hl.dsp.dpms({ action = 'on' })"
