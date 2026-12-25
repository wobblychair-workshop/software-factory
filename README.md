# nodes

The factory's node registry (factory/bin/join.sh writes nodes/<handle>.json; factory/bin/janitor.sh keeps janitor/state.json and archive/). Written only by compare-and-swap pushes, never by hand.