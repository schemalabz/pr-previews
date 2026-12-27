# For the machine of each VM check. Its store is in memory and always below the
# min-free of the module, so each create would start a garbage collection, and
# Nix 2.24.14 can crash in one that starts by itself.
{ nix.settings.min-free = 0; }
