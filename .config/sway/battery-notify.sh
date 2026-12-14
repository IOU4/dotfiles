#!/bin/bash

last_warning=100
while true; do
    lowest=100
    for supply in /sys/class/power_supply/*; do
        grep -qsx Battery "$supply/type" || continue
        grep -qsx Discharging "$supply/status" || continue
        read -r capacity < "$supply/capacity" || continue
        if [ "$capacity" -lt "$lowest" ]; then
            lowest=$capacity
        fi
    done

    if (( lowest > 15 )); then
        last_warning=100
    elif (( lowest <= 5 && last_warning > 5 )); then
        notify-send -u critical "BATTERY CRITICAL" "Battery level is at ${lowest}%! Plug in now!"
        last_warning=5
    elif (( last_warning > 15 )); then
        notify-send -u normal "Battery Low" "Battery level is at ${lowest}%."
        last_warning=15
    fi
    sleep 120
done
