#pragma once

// One-IPA pilot: unguarded — the struct is part of the superset cgame layout
// (snapshot_s.animCommands in cg_local_mp.h), so it must exist in MP builds
// too. Layout is the SP layout (static_assert below); no behavior change.
struct AnimCommand_SP
{
    int index;
    int type;
    int serverTime;
    int sequence;
    int entNum;
    int animIndex;
    int rootAnimIndex;
    float weight;
    float rate;
    float goalTime;
    int flags;
};
static_assert(sizeof(AnimCommand_SP) == 0x2C, "retail SP animation command layout changed");
