/*
 *  HnS Anti-Cheat  –  CS 1.6 / AMX Mod X
 *
 *  Detects: AutoBhop, Scroll Scripts, Strafe Helpers, SpeedHack
 *
 *  Detection methods:
 *    – FOG  (Frames On Ground): perfect jumpers land and re-jump in ≤2 frames
 *    – JOF  (Jump On First frame): first-frame jumps = dead giveaway of cheat
 *    – Timing variance: scripts produce robotic jump intervals (σ < 10 ms)
 *    – Strafe efficiency: helpers reach 90-99% theoretical-max gain per frame
 *    – Yaw sync score: how well mouse delta matches optimal strafe angle
 *    – Speed cap: XY speed impossible without hacks
 *
 *  Scoring: points accumulate → 4 suspicion levels → admin chat alert
 *  Score decays over time to avoid false-positive spam.
 *
 *  AMXBans hook: logs SteamID + score so AMXBans can pick it up later.
 */

#include <amxmodx>
#include <amxmisc>
#include <engine>
#include <fakemeta>
#include <hamsandwich>

#define PLUGIN_NAME    "HnS Anti-Cheat"
#define PLUGIN_VER     "2.1"
#define PLUGIN_AUTHOR  "AC"

// ════════════════════════════════════════════════════════
//  TUNABLE CONSTANTS  (adjust per server tick-rate)
// ════════════════════════════════════════════════════════

// Bhop / FOG
#define FOG_PERFECT           1    // ≤ this many ground frames = JOF / perfect
#define FOG_SUSPICIOUS        2    // ≤ this = suspicious
#define CONSEC_PERFECT_WARN  10    // consecutive perfect jumps before flagging
#define CONSEC_PERFECT_HIGH  20    // consecutive perfect jumps = HIGH
#define BHOP_RATIO_WARN    0.75    // perfect/total ratio threshold
#define MIN_JUMPS_FOR_RATIO  25    // don't compute ratio until N jumps

// Timing regularity (script detection)
#define TIMING_STDDEV_SCRIPT  0.007   // σ < 7 ms = almost certainly scripted
#define TIMING_STDDEV_SUSPI   0.018   // σ < 18 ms = suspicious
#define TIMING_MIN_SAMPLES      15    // need at least this many intervals

// Strafe helper
#define STRAFE_EFF_HIGH      0.93    // > 93 % of theoretical max per frame
#define STRAFE_EFF_SUSPI     0.87    // > 87 %
#define STRAFE_CONSEC_WARN    8      // consecutive "too good" strafes
#define STRAFE_CONSEC_HIGH   15
#define STRAFE_YAW_PERFECT  0.97    // yaw-sync correlation threshold

// Speed hack
#define SPEED_MAX           320.0   // max legit XY speed (bhop cap on most servers)
#define SPEED_HACK_OFFSET    60.0   // tolerance above cap

// Score thresholds
#define SCORE_LOW            25
#define SCORE_MEDIUM         55
#define SCORE_HIGH           90
#define SCORE_CRITICAL      130

// Housekeeping
#define SAMPLE_SIZE          30     // rolling window for stats
#define NOTIFY_COOLDOWN      25     // seconds between admin messages per player
#define DECAY_TICK           10     // task interval (seconds)
#define DECAY_AMOUNT          3     // score points removed per tick
#define DECAY_FLOOR           0     // never decay below this

// Cheat type bitmask
#define CHEAT_AUTOBHOP    (1<<0)
#define CHEAT_SCRIPT      (1<<1)
#define CHEAT_STRAFE      (1<<2)
#define CHEAT_SPEEDHACK   (1<<3)

// ════════════════════════════════════════════════════════
//  PLAYER STATE
// ════════════════════════════════════════════════════════

// Ground / jump
new g_iFOGCounter[33]            // frames on ground since last landing
new bool:g_bGroundLast[33]       // was on ground last think
new g_iJumpTotal[33]
new g_iJumpPerfect[33]           // FOG ≤ FOG_SUSPICIOUS
new g_iJumpJOF[33]               // FOG ≤ FOG_PERFECT (first-frame jumps)
new g_iConsecPerfect[33]
new Float:g_fLastJumpTime[33]
new Float:g_fJumpIntervals[33][SAMPLE_SIZE]
new g_iIntervalIdx[33]
new g_iIntervalCount[33]

// Strafe
new Float:g_fVelPrev[33][3]
new g_iStrafeConsecGood[33]
new Float:g_fStrafeEffSamples[33][SAMPLE_SIZE]
new g_iStrafeEffIdx[33]
new Float:g_fAnglePrev[33][3]    // previous view angles
new Float:g_fYawSyncSamples[33][SAMPLE_SIZE]
new g_iYawSyncIdx[33]

// Suspicion
new g_iScore[33]
new g_iCheatMask[33]
new Float:g_fLastNotify[33]
new Float:g_fLastDecay[33]

// Messaging
new g_msgSayText

// ════════════════════════════════════════════════════════
//  INIT
// ════════════════════════════════════════════════════════

public plugin_init()
{
    register_plugin(PLUGIN_NAME, PLUGIN_VER, PLUGIN_AUTHOR)

    register_forward(FM_PlayerPreThink,  "fw_PreThink")
    register_forward(FM_CmdStart,        "fw_CmdStart")

    set_task(float(DECAY_TICK), "task_Decay", _, _, _, "b")

    register_clcmd("say /acstatus",      "cmd_ACStatus")
    register_clcmd("say /accheck",       "cmd_ACCheck")
    register_clcmd("say_team /acstatus", "cmd_ACStatus")

    g_msgSayText = get_user_msgid("SayText")

    server_print("[AC] %s v%s loaded.", PLUGIN_NAME, PLUGIN_VER)
}

public client_putinserver(id)  reset_player(id)
public client_disconnect(id)   reset_player(id)

reset_player(id)
{
    g_iFOGCounter[id]      = 0
    g_bGroundLast[id]      = false
    g_iJumpTotal[id]       = 0
    g_iJumpPerfect[id]     = 0
    g_iJumpJOF[id]         = 0
    g_iConsecPerfect[id]   = 0
    g_fLastJumpTime[id]    = 0.0
    g_iIntervalIdx[id]     = 0
    g_iIntervalCount[id]   = 0
    g_iStrafeConsecGood[id]= 0
    g_iStrafeEffIdx[id]    = 0
    g_iYawSyncIdx[id]      = 0
    g_iScore[id]           = 0
    g_iCheatMask[id]       = 0
    g_fLastNotify[id]      = 0.0
    g_fLastDecay[id]       = 0.0
    g_fVelPrev[id][0]      = 0.0
    g_fVelPrev[id][1]      = 0.0
    g_fVelPrev[id][2]      = 0.0
    g_fAnglePrev[id][0]    = 0.0
    g_fAnglePrev[id][1]    = 0.0
    g_fAnglePrev[id][2]    = 0.0

    for (new i = 0; i < SAMPLE_SIZE; i++)
    {
        g_fJumpIntervals[id][i]    = 0.0
        g_fStrafeEffSamples[id][i] = 0.0
        g_fYawSyncSamples[id][i]   = 0.0
    }
}

// ════════════════════════════════════════════════════════
//  PRE-THINK  –  runs every server frame per player
//  Used to count FOG (Frames On Ground)
// ════════════════════════════════════════════════════════

public fw_PreThink(id)
{
    if (!is_user_alive(id) || is_user_bot(id))
        return FMRES_IGNORED

    new bool:bOnGround = bool:(pev(id, pev_flags) & FL_ONGROUND)

    if (bOnGround)
    {
        g_iFOGCounter[id]++
    }
    else
    {
        // Just left ground – reset counter for next landing
        if (g_bGroundLast[id])
            g_iFOGCounter[id] = 0
    }

    g_bGroundLast[id] = bOnGround

    return FMRES_IGNORED
}

// ════════════════════════════════════════════════════════
//  CMD-START  –  player input, called before physics
// ════════════════════════════════════════════════════════

public fw_CmdStart(id, uc_handle, seed)
{
    if (!is_user_alive(id) || is_user_bot(id))
        return FMRES_IGNORED

    new buttons    = get_uc(uc_handle, UC_Buttons)
    new oldbuttons = pev(id, pev_oldbuttons)
    new bool:bOnGround = bool:(pev(id, pev_flags) & FL_ONGROUND)

    new Float:fVel[3], Float:fAng[3]
    pev(id, pev_velocity,  fVel)
    pev(id, pev_v_angle,   fAng)

    // ── Jump pressed (edge) ──────────────────────────────
    new bool:bJumpEdge = bool:((buttons & IN_JUMP) && !(oldbuttons & IN_JUMP))

    if (bJumpEdge)
        module_bhop(id, bOnGround)

    // ── In-air strafe analysis ────────────────────────────
    if (!bOnGround && g_iJumpTotal[id] >= 3)
        module_strafe(id, fVel, fAng, buttons)

    // ── Speed check (only when on ground, avoids bhop speed) ──
    if (bOnGround)
        module_speedcheck(id, fVel)

    // Keep previous state
    g_fVelPrev[id][0] = fVel[0]
    g_fVelPrev[id][1] = fVel[1]
    g_fVelPrev[id][2] = fVel[2]
    g_fAnglePrev[id][0] = fAng[0]
    g_fAnglePrev[id][1] = fAng[1]
    g_fAnglePrev[id][2] = fAng[2]

    return FMRES_IGNORED
}

// ════════════════════════════════════════════════════════
//  MODULE: BHOP  (FOG + JOF + ratio)
// ════════════════════════════════════════════════════════

module_bhop(id, bool:bOnGround)
{
    new Float:fNow = get_gametime()

    if (!bOnGround)
        return   // air jump – skip

    new iGroundFrames = g_iFOGCounter[id]

    // Record timing interval
    if (g_fLastJumpTime[id] > 0.0)
    {
        new Float:fInterval = fNow - g_fLastJumpTime[id]
        if (fInterval > 0.0 && fInterval < 3.0)
        {
            g_fJumpIntervals[id][g_iIntervalIdx[id]] = fInterval
            g_iIntervalIdx[id] = (g_iIntervalIdx[id] + 1) % SAMPLE_SIZE
            if (g_iIntervalCount[id] < SAMPLE_SIZE) g_iIntervalCount[id]++
        }
    }
    g_fLastJumpTime[id] = fNow
    g_iJumpTotal[id]++

    // ── JOF / perfect jump classification ─────────────────
    if (iGroundFrames <= FOG_PERFECT)
    {
        // First-frame jump – hardest to do manually, easy for cheats
        g_iJumpJOF[id]++
        g_iJumpPerfect[id]++
        g_iConsecPerfect[id]++
    }
    else if (iGroundFrames <= FOG_SUSPICIOUS)
    {
        g_iJumpPerfect[id]++
        g_iConsecPerfect[id]++
    }
    else
    {
        // Non-suspicious jump – bleed off consecutive counter
        if (g_iConsecPerfect[id] > 0)
            g_iConsecPerfect[id]--
    }

    // ── Consecutive suspicious jumps ──────────────────────
    if (g_iConsecPerfect[id] >= CONSEC_PERFECT_HIGH)
    {
        score_add(id, 8, CHEAT_AUTOBHOP,
            "AutoBhop – FOG:%d  consec:%d  JOF:%d",
            iGroundFrames, g_iConsecPerfect[id], g_iJumpJOF[id])
    }
    else if (g_iConsecPerfect[id] == CONSEC_PERFECT_WARN)
    {
        score_add(id, 4, CHEAT_AUTOBHOP,
            "Bhop suspect – FOG:%d  consec:%d  JOF:%d",
            iGroundFrames, g_iConsecPerfect[id], g_iJumpJOF[id])
    }

    // ── Perfect-jump ratio check ───────────────────────────
    if (g_iJumpTotal[id] >= MIN_JUMPS_FOR_RATIO)
    {
        new Float:fRatioPerfect = float(g_iJumpPerfect[id]) / float(g_iJumpTotal[id])
        new Float:fRatioJOF     = float(g_iJumpJOF[id])    / float(g_iJumpTotal[id])

        // Check every 10 jumps so we don't spam
        if (g_iJumpTotal[id] % 10 == 0)
        {
            if (fRatioJOF > 0.70)
            {
                score_add(id, 6, CHEAT_AUTOBHOP,
                    "JOF ratio %.0f%%  (tot:%d jof:%d)",
                    fRatioJOF * 100.0, g_iJumpTotal[id], g_iJumpJOF[id])
            }
            else if (fRatioPerfect > BHOP_RATIO_WARN)
            {
                score_add(id, 3, CHEAT_AUTOBHOP,
                    "Perfect ratio %.0f%%  (tot:%d perf:%d)",
                    fRatioPerfect * 100.0, g_iJumpTotal[id], g_iJumpPerfect[id])
            }
        }
    }

    // ── Script timing variance (run after enough samples) ─
    if (g_iIntervalCount[id] >= TIMING_MIN_SAMPLES)
    {
        if (g_iJumpTotal[id] % 5 == 0)
            module_timing(id)
    }
}

// ════════════════════════════════════════════════════════
//  MODULE: TIMING VARIANCE
//  Scripts = robotic intervals → very low σ
// ════════════════════════════════════════════════════════

module_timing(id)
{
    new Float:fSum   = 0.0
    new Float:fSumSq = 0.0
    new iN = 0

    for (new i = 0; i < SAMPLE_SIZE; i++)
    {
        new Float:v = g_fJumpIntervals[id][i]
        if (v > 0.02 && v < 2.0)
        {
            fSum += v
            iN++
        }
    }
    if (iN < TIMING_MIN_SAMPLES) return

    new Float:fMean = fSum / float(iN)

    for (new i = 0; i < SAMPLE_SIZE; i++)
    {
        new Float:v = g_fJumpIntervals[id][i]
        if (v > 0.02 && v < 2.0)
        {
            new Float:d = v - fMean
            fSumSq += d * d
        }
    }

    new Float:fStdDev = floatsqroot(fSumSq / float(iN))

    // Only flag if jumping reasonably fast (slow casual jumping has low variance naturally)
    if (fMean > 0.60) return  // very slow jumper, not a bhopper

    if (fStdDev < TIMING_STDDEV_SCRIPT)
    {
        score_add(id, 12, CHEAT_SCRIPT,
            "Script timing – σ:%.4fs  μ:%.3fs  n:%d",
            fStdDev, fMean, iN)
    }
    else if (fStdDev < TIMING_STDDEV_SUSPI)
    {
        score_add(id, 5, CHEAT_SCRIPT,
            "Timing suspect – σ:%.4fs  μ:%.3fs  n:%d",
            fStdDev, fMean, iN)
    }
}

// ════════════════════════════════════════════════════════
//  MODULE: STRAFE HELPER
//
//  Two signals:
//    1. Velocity efficiency vs theoretical max
//    2. Yaw-sync score: how well Δyaw aligns with optimal strafe angle
//
//  In CS 1.6 (air_accel=10, tick ~10ms):
//    optimal gain ≈ accel * wishspeed * dt * cos(θ_opt)
//    For a strafe with A/D keys, wishspeed = 30 u/s → max gain ≈ 3-4 u/frame
//    We normalise against 3.5 as a practical baseline.
// ════════════════════════════════════════════════════════

module_strafe(id, Float:fVel[], Float:fAng[], buttons)
{
    new bool:bLeft  = bool:((buttons & IN_MOVELEFT)  && !(buttons & IN_MOVERIGHT))
    new bool:bRight = bool:((buttons & IN_MOVERIGHT) && !(buttons & IN_MOVELEFT))

    if (!bLeft && !bRight) return

    new Float:fSpeedNow  = _xy_speed(fVel)
    new Float:fSpeedPrev = _xy_speed(g_fVelPrev[id])

    if (fSpeedNow < 80.0 || fSpeedPrev < 80.0) return

    new Float:fGain = fSpeedNow - fSpeedPrev

    // ── Velocity efficiency ───────────────────────────────
    if (fGain > 0.05)
    {
        // Normalise: ideal gain per frame at this speed is roughly 3.5 u/frame
        // At very high speeds the gain is smaller; scale down accordingly
        new Float:fIdeal = 3.5
        if (fSpeedNow > 280.0) fIdeal = 2.0

        new Float:fEff = fGain / fIdeal
        if (fEff > 1.0) fEff = 1.0

        g_fStrafeEffSamples[id][g_iStrafeEffIdx[id]] = fEff
        g_iStrafeEffIdx[id] = (g_iStrafeEffIdx[id] + 1) % SAMPLE_SIZE

        if (fEff >= STRAFE_EFF_HIGH)
            g_iStrafeConsecGood[id]++
        else if (fEff < STRAFE_EFF_SUSPI && g_iStrafeConsecGood[id] > 0)
            g_iStrafeConsecGood[id]--

        if (g_iStrafeConsecGood[id] >= STRAFE_CONSEC_HIGH)
        {
            new Float:fAvg = _avg_sample(g_fStrafeEffSamples[id])
            score_add(id, 7, CHEAT_STRAFE,
                "StrafeHelper – eff:%.1f%%  consec:%d",
                fAvg * 100.0, g_iStrafeConsecGood[id])
        }
        else if (g_iStrafeConsecGood[id] == STRAFE_CONSEC_WARN)
        {
            new Float:fAvg = _avg_sample(g_fStrafeEffSamples[id])
            score_add(id, 3, CHEAT_STRAFE,
                "Strafe suspect – eff:%.1f%%  consec:%d",
                fAvg * 100.0, g_iStrafeConsecGood[id])
        }
    }

    // ── Yaw-sync analysis ─────────────────────────────────
    // Optimal strafe: the yaw should change in the direction opposite the strafe key
    // and the magnitude should match  asin(accel * dt / speed)  (≈ sin⁻¹(0.11) ≈ 6.3° at 320 u/s)
    new Float:fYawDelta = fAng[1] - g_fAnglePrev[id][1]
    // Normalise -180..180
    while (fYawDelta >  180.0) fYawDelta -= 360.0
    while (fYawDelta < -180.0) fYawDelta += 360.0

    new Float:fOptimalYaw = (fSpeedNow > 0.0) ? (floatasin(10.0 * 0.01 / (fSpeedNow / 100.0), radian) * (180.0 / 3.14159265)) : 0.0

    // Sign: strafe right → yaw left (negative delta) and vice-versa
    new Float:fExpectedSign = bRight ? -1.0 : 1.0
    new Float:fSync = (fYawDelta * fExpectedSign) / (fOptimalYaw + 0.001)
    if (fSync < 0.0) fSync = 0.0
    if (fSync > 1.0) fSync = 1.0

    g_fYawSyncSamples[id][g_iYawSyncIdx[id]] = fSync
    g_iYawSyncIdx[id] = (g_iYawSyncIdx[id] + 1) % SAMPLE_SIZE

    new Float:fAvgSync = _avg_sample(g_fYawSyncSamples[id])
    if (fAvgSync >= STRAFE_YAW_PERFECT && g_iStrafeConsecGood[id] >= STRAFE_CONSEC_WARN)
    {
        score_add(id, 5, CHEAT_STRAFE,
            "Yaw-sync %.1f%%  (strafe helper signature)",
            fAvgSync * 100.0)
    }
}

// ════════════════════════════════════════════════════════
//  MODULE: SPEED HACK
// ════════════════════════════════════════════════════════

module_speedcheck(id, Float:fVel[])
{
    new Float:fXY = _xy_speed(fVel)
    if (fXY > SPEED_MAX + SPEED_HACK_OFFSET)
    {
        score_add(id, 6, CHEAT_SPEEDHACK,
            "SpeedHack – %.1f u/s  (max:%.0f)",
            fXY, SPEED_MAX)
    }
}

// ════════════════════════════════════════════════════════
//  SCORE SYSTEM
// ════════════════════════════════════════════════════════

score_add(id, iPoints, iCheatType, const sFmt[], any:...)
{
    new sDetail[192]
    vformat(sDetail, sizeof(sDetail), sFmt, 5)

    g_iScore[id]     += iPoints
    g_iCheatMask[id] |= iCheatType

    new Float:fNow = get_gametime()
    new iLevel = suspicion_level(id)

    // Always log to file
    new sName[33], sAuth[32], sIP[22]
    get_user_name(id, sName, sizeof(sName))
    get_user_authid(id, sAuth, sizeof(sAuth))
    get_user_ip(id, sIP, sizeof(sIP), 1)
    log_amx("[AC] %s | %s | %s | score:%d level:%d | %s",
        sName, sAuth, sIP, g_iScore[id], iLevel, sDetail)

    // Throttle admin chat
    if (fNow - g_fLastNotify[id] < float(NOTIFY_COOLDOWN))
        return

    if (iLevel < 1) return

    g_fLastNotify[id] = fNow
    notify_admins(id, iLevel, sDetail)
}

suspicion_level(id)
{
    new s = g_iScore[id]
    if (s >= SCORE_CRITICAL) return 4
    if (s >= SCORE_HIGH)     return 3
    if (s >= SCORE_MEDIUM)   return 2
    if (s >= SCORE_LOW)      return 1
    return 0
}

// ════════════════════════════════════════════════════════
//  ADMIN NOTIFICATION  (colored chat)
// ════════════════════════════════════════════════════════

notify_admins(id, iLevel, const sDetail[])
{
    new sName[33], sAuth[32], sIP[22], sTypes[96]
    get_user_name(id, sName, sizeof(sName))
    get_user_authid(id, sAuth, sizeof(sAuth))
    get_user_ip(id, sIP, sizeof(sIP), 1)
    build_cheat_str(id, sTypes, sizeof(sTypes))

    new sLevel[12]
    switch (iLevel)
    {
        case 1: copy(sLevel, sizeof(sLevel), "LOW")
        case 2: copy(sLevel, sizeof(sLevel), "MEDIUM")
        case 3: copy(sLevel, sizeof(sLevel), "HIGH")
        case 4: copy(sLevel, sizeof(sLevel), "CRITICAL")
    }

    // Line 1: player + level + cheat types
    new sMsgA[192]
    formatex(sMsgA, sizeof(sMsgA),
        "^1[^3AC^1] ^4%s ^1[^3%s^1 score:^4%d^1] ^3%s",
        sName, sLevel, g_iScore[id], sTypes)

    // Line 2: detail + auth
    new sMsgB[192]
    formatex(sMsgB, sizeof(sMsgB),
        "^1[^3AC^1] ^1%s  ^3SID:^4%s ^3IP:^4%s",
        sDetail, sAuth, sIP)

    for (new i = 1; i <= get_maxplayers(); i++)
    {
        if (!is_user_connected(i) || is_user_bot(i)) continue
        if (!access(i, ADMIN_CHEATS)) continue

        _color_msg(i, sMsgA)
        _color_msg(i, sMsgB)
    }
}

build_cheat_str(id, sDest[], iLen)
{
    new sBuf[96]
    sBuf[0] = EOS
    if (g_iCheatMask[id] & CHEAT_AUTOBHOP)  add(sBuf, sizeof(sBuf), "AutoBhop ")
    if (g_iCheatMask[id] & CHEAT_SCRIPT)    add(sBuf, sizeof(sBuf), "Script ")
    if (g_iCheatMask[id] & CHEAT_STRAFE)    add(sBuf, sizeof(sBuf), "StrafeHelper ")
    if (g_iCheatMask[id] & CHEAT_SPEEDHACK) add(sBuf, sizeof(sBuf), "SpeedHack ")
    if (strlen(sBuf) == 0) copy(sBuf, sizeof(sBuf), "?")
    copy(sDest, iLen, sBuf)
}

_color_msg(id, const msg[])
{
    message_begin(MSG_ONE, g_msgSayText, _, id)
    write_byte(id)
    write_string(msg)
    message_end()
}

// ════════════════════════════════════════════════════════
//  SCORE DECAY  –  runs every DECAY_TICK seconds
//  Gradual decay reduces false positives for casual players
//  who occasionally land a few good jumps.
// ════════════════════════════════════════════════════════

public task_Decay()
{
    for (new id = 1; id <= get_maxplayers(); id++)
    {
        if (!is_user_connected(id)) continue
        if (g_iScore[id] <= DECAY_FLOOR) continue

        // Only decay if player has not triggered a new detection recently
        new Float:fNow = get_gametime()
        if (fNow - g_fLastNotify[id] > float(NOTIFY_COOLDOWN) * 2)
        {
            g_iScore[id] -= DECAY_AMOUNT
            if (g_iScore[id] < DECAY_FLOOR) g_iScore[id] = DECAY_FLOOR

            if (g_iScore[id] < SCORE_LOW)
                g_iCheatMask[id] = 0
        }
    }
}

// ════════════════════════════════════════════════════════
//  ADMIN COMMANDS
// ════════════════════════════════════════════════════════

public cmd_ACStatus(id)
{
    if (!access(id, ADMIN_CHEATS))
    {
        client_print(id, print_chat, "[AC] Access denied.")
        return PLUGIN_HANDLED
    }

    client_print(id, print_console, "")
    client_print(id, print_console, "══ HnS Anti-Cheat  ─  Status ══")
    client_print(id, print_console, " #  Name              Score  Lvl  Types               Jumps  Perfect  JOF")
    client_print(id, print_console, "──────────────────────────────────────────────────────────────────────────")

    new bAny = false
    for (new i = 1; i <= get_maxplayers(); i++)
    {
        if (!is_user_connected(i) || g_iScore[i] <= 0) continue
        bAny = true

        new sName[33], sTypes[48]
        get_user_name(i, sName, sizeof(sName))
        build_cheat_str(i, sTypes, sizeof(sTypes))

        client_print(id, print_console,
            "[%2d] %-16s  %4d   %d    %-18s  %4d   %4d    %4d",
            i, sName, g_iScore[i], suspicion_level(i),
            sTypes, g_iJumpTotal[i], g_iJumpPerfect[i], g_iJumpJOF[i])
    }

    if (!bAny)
        client_print(id, print_console, " No suspicious players detected.")

    client_print(id, print_console, "══════════════════════════════════════════════════════════════════════════")
    return PLUGIN_HANDLED
}

public cmd_ACCheck(id)
{
    if (!access(id, ADMIN_CHEATS))
    {
        client_print(id, print_chat, "[AC] Access denied.")
        return PLUGIN_HANDLED
    }

    client_print(id, print_console, "══ AC per-player detail ══")
    for (new i = 1; i <= get_maxplayers(); i++)
    {
        if (!is_user_connected(i)) continue

        new sName[33], sAuth[32], sIP[22], sTypes[64]
        get_user_name(i, sName, sizeof(sName))
        get_user_authid(i, sAuth, sizeof(sAuth))
        get_user_ip(i, sIP, sizeof(sIP), 1)
        build_cheat_str(i, sTypes, sizeof(sTypes))

        new Float:fAvgEff = _avg_sample(g_fStrafeEffSamples[i])
        new Float:fAvgSync= _avg_sample(g_fYawSyncSamples[i])

        client_print(id, print_console,
            "[%2d] %-16s %s  %s", i, sName, sAuth, sIP)
        client_print(id, print_console,
            "     Score:%-4d Lvl:%d  Cheats:%s",
            g_iScore[i], suspicion_level(i), sTypes)
        client_print(id, print_console,
            "     Jumps:%-4d Perf:%-4d JOF:%-4d ConsecPerf:%d",
            g_iJumpTotal[i], g_iJumpPerfect[i], g_iJumpJOF[i], g_iConsecPerfect[i])
        client_print(id, print_console,
            "     StrafeEff:%.1f%%  YawSync:%.1f%%  StrafeConsec:%d",
            fAvgEff * 100.0, fAvgSync * 100.0, g_iStrafeConsecGood[i])
        client_print(id, print_console, "")
    }
    return PLUGIN_HANDLED
}

// ════════════════════════════════════════════════════════
//  HELPERS
// ════════════════════════════════════════════════════════

stock Float:_xy_speed(Float:v[3])
    return floatsqroot(v[0]*v[0] + v[1]*v[1])

stock Float:_avg_sample(Float:arr[SAMPLE_SIZE])
{
    new Float:fSum = 0.0
    new iN = 0
    for (new i = 0; i < SAMPLE_SIZE; i++)
    {
        if (arr[i] > 0.0) { fSum += arr[i]; iN++ }
    }
    return iN > 0 ? fSum / float(iN) : 0.0
}

/* vim: set ft=sourcepawn: */
