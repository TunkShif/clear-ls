# Deliberate Pass-1 syntax error in a sibling required file, simulating real
# mid-refactor work where whole-program compilation aborts before macro
# expansion completes (just like an unfinished edit in another file, a missing
# require, or a macro-time raise).
def wip_unfinished(x :
