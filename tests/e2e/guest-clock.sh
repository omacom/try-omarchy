#!/bin/bash

# The guest reads its clock somewhere inside the SSH round trip. Allow one
# second of skew on either side, but don't let a slow sample hide a bad clock.
check_guest_clock() {
  local name=$1 before sample after
  before=$(date +%s)
  if ! sample=$(guest date +%s) || [[ ! $sample =~ ^[1-9][0-9]{0,10}$ ]]; then
    miss "could not read $name clock after a Mac wake"
    return
  fi
  after=$(date +%s)
  if ((after < before || after - before > 2)); then
    miss "unreliable Mac time interval while checking $name clock after a Mac wake"
  elif ((sample < before - 1)); then
    miss "$name clock is at least $((before - sample)) s behind after a Mac wake"
  elif ((sample > after + 1)); then
    miss "$name clock is at least $((sample - after)) s ahead after a Mac wake"
  else
    pass "$name clock recovers right after a Mac wake"
  fi
}
