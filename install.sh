#!/usr/bin/env bash
# Встановлює git та ssh (якщо їх немає) і додає команду ghm
exec bash "$(dirname -- "$0")/ghm.sh" install
