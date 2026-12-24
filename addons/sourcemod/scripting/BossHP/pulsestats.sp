// PulseStats (https://github.com/PulseStats/PulseStats): the boss fights, as events for its daemon.
//
// Optional at every level: built without <pulsestats> (see the #tryinclude in BossHP.sp) this file is only the
// empty functions at its end, and built with it but run without pulsestats_core loaded, PS_Ready() is false and
// nothing is sent. The events are built with PulseStatsEvent: pulsestats_core does the JSON, so this plugin needs
// <pulsestats> and nothing else. Everything it needs is inside this plugin - the hits table, the boss's config, its health -
// which is why it lives here rather than in a plugin listening to the forwards.
//
//   boss_start    a fight began: the boss, the map, how full the server was, the health it started with.
//                 Sent on the boss's FIRST READ HEALTH and not when it is initialized, which is a frame or
//                 more earlier and before `iBaseHealth` exists (Boss_Process reads it): at initialization it
//                 would carry max_health 0, and count a fight for a misconfigured boss dropped a moment later
//   boss_damage   what a human dealt, added up PER BOSS AND PER PLAYER and sent every
//                 sm_bosshp_pulsestats_interval seconds, with `hits`: it hangs off Hits_Add(), the one place
//                 every hit on a boss goes through, so a counter boss gives 1 per hit and a breakable one
//                 the health it actually lost
//   boss_kill     a human died to an attacker that is not a player while a fight was on: the boss's kill.
//                 The damage a boss deals is not followed at all - a boss hurts through its map's triggers,
//                 which nothing ties to it - only the death is, and a death a player caused (a zombie's,
//                 or the human's own: an admin's slay is attacker == victim) is never the boss's
//   boss_dead     it was defeated, then one boss_fight_end per hitter in this plugin's own ranking, with `rank`
//   boss_win      the round ended with the zombies while a fight was still on: one per boss still standing
//
// How a fight ended goes with boss_dead, boss_win and every boss_fight_end (PS_SetResult): what the boss's health is
// counted in, how much of it was left, and what the players did to it. boss_fight_end has the player's `share` too.
//
// What any of it is WORTH is the PulseStats game pack's (games/css_ze.json), not this plugin's.
//
// MinPlayers: while the daemon counts nothing (fewer than its `MinPlayers` on the server) the damage, the
// kills and the ranking are not added up or sent - PS_Points() is that test. `boss_start` and `boss_dead`
// are not points, so they are sent whatever the player count is.
//
// Cost without PulseStats: whether a core is there is CACHED (g_bPsAvailable, from OnAllPluginsLoaded and the
// "pulsestats" library being added or removed), and every entry point below returns on that bool, or on the cvar,
// before it looks anything up or formats a boss name. A server without pulsestats_core pays one bool test per hit,
// per boss frame and per death, and nothing else.
//
// It does not implement PulseStats_OnNotify: pulsestats_core fires that forward in every plugin that has it,
// and pulsestats_zombie is the one that shows the daemon's messages.

#if defined _pulsestats_included

#define PS_TEAM_ZOMBIES   2
#define PS_TEAM_HUMANS    3
// "<map>_<boss>", and it has to survive the trip: the daemon stores an entity's target_name in a
// VARCHAR(128) and refuses a longer one outright
#define PS_BOSS_NAME      128

ConVar g_cvPsEnable;
ConVar g_cvPsInterval;

// A core is loaded and has PulseStatsEvent (#463). Every other native this file calls is OLDER than
// PulseStatsEvent.Send - PulseStats_MarkClientActive (#158), PulseStats_AreStatsCounted,
// PulseStats_EventCountsWhenEmpty and PulseStats_NoteHeldEvent (#258) - so a core that has it has them all, and
// this one check stands for all of them. Updated by PS_UpdateAvailability, never looked up per call.
bool g_bPsAvailable;
// PulseStatsJson (#467) is newer than PulseStatsEvent: a core between the two sends the events but cannot
// name a boss (PS_DeclareBoss)
bool g_bPsJson;
// damage was added up since the last flush: the flush timer has nothing to walk otherwise
bool g_bPsPending;

char g_sPsMap[PLATFORM_MAX_PATH];

// Everything about a fight is kept ON its boss (g_aBoss), never in a global "current fight": a map runs
// several bosses, one after the other or at once, and a global held only the one initialized LAST - a second
// boss config initializing mid-fight reset it, and the boss_win of the boss still standing was never sent.
//   bPsStarted   boss_start went out for it: a boss whose health was never read is no fight that happened
//   iPsHumans    how many humans and zombies were alive when it was initialized
//   iPsZombies
//   iPsHits      how many times it was hit, whatever a hit is worth: the one measure every kind of boss has
//   iPsHealth    its health as its entity last reported it (PS_OnBossHealth)
//   fPsStart     when boss_start went out

void PS_OnPluginStart()
{
	g_cvPsEnable = CreateConVar("sm_bosshp_pulsestats", "1",
		"Send the boss fights to PulseStats (0 = off; nothing is sent either way without pulsestats_core).",
		_, true, 0.0, true, 1.0);
	g_cvPsInterval = CreateConVar("sm_bosshp_pulsestats_interval", "2.0",
		"Seconds the damage of a fight is added up per player before it is sent as one boss_damage.",
		_, true, 0.5, true, 30.0);

	// round_end is not hooked here: the plugin's own handler frees the bosses, and the damage still pending
	// on them has to go first, so the call is at the top of that handler instead (BossHP.sp)
	HookEvent("player_death", PS_Event_PlayerDeath, EventHookMode_Post);
	CreateTimer(g_cvPsInterval.FloatValue, PS_Timer_Flush);
}

/** OnAllPluginsLoaded, and a library added or removed (BossHP.sp): is there a core to talk to. */
void PS_OnLibraryChanged(const char[] name)
{
	if (strcmp(name, "pulsestats", false) == 0)
		PS_UpdateAvailability();
}

void PS_UpdateAvailability()
{
	g_bPsAvailable = LibraryExists("pulsestats")
		&& GetFeatureStatus(FeatureType_Native, "PulseStatsEvent.Send") == FeatureStatus_Available;
	g_bPsJson = g_bPsAvailable
		&& GetFeatureStatus(FeatureType_Native, "PulseStatsJson.PulseStatsJson") == FeatureStatus_Available;
}

/**
 * True while there is a core to take the events and the cvar says to send them. The core queues the events
 * itself while the daemon is unreachable. Two bool tests: this is asked per hit and per boss frame.
 */
bool PS_Ready()
{
	return g_bPsAvailable && g_cvPsEnable.BoolValue;
}

/**
 * True while an event worth POINTS is worth sending: the daemon is counting stats.
 *
 * `boss_start` and `boss_dead` do not go through this - they are the fight's own record, and the daemon counts
 * them below MinPlayers because their event type says so. Everything per player does: the damage dealt, the
 * kill, the per-hitter ranking of a dead boss.
 */
bool PS_Points(const char[] name)
{
	// PulseStats_ShouldPushPoints calls PulseStats_AreStatsCounted, PulseStats_EventCountsWhenEmpty and
	// PulseStats_NoteHeldEvent, all older than PulseStatsEvent.Send: PS_Ready() is the check for the three
	return PS_Ready() && PulseStats_ShouldPushPoints(name);
}

void PS_OnMapStart()
{
	GetCurrentMap(g_sPsMap, sizeof(g_sPsMap));
}

void PS_OnMapEnd()
{
	// the map's boss damage belongs to the map period pulsestats_zombie's map_end closes
	PS_Flush();
}

void PS_OnClientDisconnect(int client)
{
	// what they dealt goes before the core closes their session
	PS_Flush(client);
}

void PS_OnRoundStart()
{
	PS_Flush();                  // what was hit after round_end is not the next round's
}

// --------------------------------------------------------------------------------------------------
// The fight
// --------------------------------------------------------------------------------------------------
/**
 * A boss's entities were found: the humans are in a fight with it.
 *
 * It does NOT push boss_start - PS_PushStart does, on the first health the plugin reads off the boss. What
 * happens here is only who is in the fight, kept on the boss itself.
 */
void PS_OnBossInitialized(CBoss Boss)
{
	int iHumans, iZombies;
	PS_CountTeams(iHumans, iZombies);
	Boss.SetInt("iPsHumans", iHumans);
	Boss.SetInt("iPsZombies", iZombies);
}

/**
 * The boss was processed: its health is known now, which is the moment the fight is worth an event.
 *
 * Called from the plugin's own per-frame processing (BossHP/boss.sp), right where it raises `iBaseHealth`,
 * and it is cheap on purpose - a boss is processed every frame, so for the rest of the fight this reads one
 * flag off the boss and returns.
 */
void PS_OnBossProcessed(CBoss Boss)
{
	if (!PS_Ready() || Boss.GetBool("bPsStarted", false) || Boss.iBaseHealth <= 0)
		return;

	char sName[PS_BOSS_NAME];
	if (PS_BossName(Boss, sName, sizeof(sName)))
		PS_PushStart(Boss, sName);
}

/**
 * boss_start, once per boss and never twice.
 *
 * Every other event of a fight goes through here first, so the daemon cannot be told that a boss took damage,
 * died or wiped the humans before it was told that the fight began - which is also what keeps a fight counted
 * when a boss is beaten in the same frame its health first appeared.
 *
 * `bPsStarted` is set only once boss_start has really gone out: with no core (or the cvar at 0) the fight is
 * not marked, so a core loaded or the cvar turned back on mid-fight sends the boss_start first, at the next
 * processed frame, and never a boss_damage / boss_dead / boss_win for a fight the daemon did not see begin.
 */
void PS_PushStart(CBoss Boss, const char[] sName)
{
	if (!PS_Ready() || Boss.GetBool("bPsStarted", false))
		return;

	PS_DeclareBoss(Boss, sName);

	PulseStatsEvent start = new PulseStatsEvent("boss_start");
	start.SetString("boss", sName);
	start.SetString("map", g_sPsMap);
	// how full the server was when it started: games/css_ze.json declares both as required, and a stat about
	// a boss fight is meaningless without knowing how many people were in it
	start.SetInt("humans_count", Boss.GetInt("iPsHumans", 0));
	start.SetInt("zombies_count", Boss.GetInt("iPsZombies", 0));
	// the health it really started with. iBaseHealth is 0 until the boss has been processed once, which is
	// what this event now waits for: "a fight against a boss with 0 health" was every fight ever stored
	start.SetInt("max_health", Boss.iBaseHealth);
	PS_SetKind(start, Boss);
	start.Send();
	Boss.SetBool("bPsStarted", true);
	Boss.SetFloat("fPsStart", GetGameTime());
}

/**
 * What kind of boss it is, and what its health is counted in.
 *
 * `unit` is what matters: `damage` is a breakable, each hit takes the damage of the bullet, and `hits` is a boss that
 * loses the same whatever hit it - a math_counter its map subtracts from, or a breakable whose hurttrigger only says
 * that it fired. 5000 of one and 5000 of the other are not the same boss.
 */
void PS_SetKind(PulseStatsEvent event, CBoss Boss)
{
	event.SetString("kind", Boss.IsBreakable ? "breakable" : Boss.IsHPBar ? "hpbar" : "counter");
	event.SetString("unit", Hits_CountsDamage(Boss) ? "damage" : "hits");
}

/**
 * How the fight ended: the same fields on boss_dead, boss_win and boss_fight_end.
 *
 *   max_health    the most health it had
 *   health_left   what it had left: 0 when it was beaten, more when its map ended the fight (PS_HealthLeft)
 *   dealt         what the players took off it, in `unit`
 *   total_hits    in how many hits, whatever the unit
 *   hitters       how many players did
 *   duration      seconds since boss_start
 */
void PS_SetResult(PulseStatsEvent event, CBoss Boss, int iHitters, int iDealt)
{
	PS_SetKind(event, Boss);
	event.SetInt("max_health", Boss.iBaseHealth);
	event.SetInt("health_left", PS_HealthLeft(Boss));
	event.SetInt("dealt", iDealt);
	event.SetInt("total_hits", Boss.GetInt("iPsHits", 0));
	event.SetInt("hitters", iHitters);
	event.SetInt("duration", RoundFloat(GetGameTime() - Boss.GetFloat("fPsStart", GetGameTime())));
}

/** Everybody who hit the boss, best first (their count is returned), and what they dealt together. */
int PS_GetHitters(CBoss Boss, int iHits[MAXPLAYERS + 1], int aClients[MAXPLAYERS], int &iDealt)
{
	Hits_Get(Boss, iHits);
	int iCount = Hits_GetRanking(iHits, aClients);

	iDealt = 0;
	for (int i = 0; i < iCount; i++)
		iDealt += iHits[aClients[i]];

	return iCount;
}

/**
 * An entity of the boss reported its health: kept, because a boss whose entity is removed has none to read any more.
 *
 * BossHP reads the health once a frame. A breakable is removed the moment it breaks, so the last health that was read
 * is the one from BEFORE the hits that broke it - the outputs of those hits are what says it went down to 0.
 */
void PS_OnBossHealth(CBoss Boss, int entity)
{
	if (!PS_Ready() || !Boss.dConfig.bPulseStats)
		return;

	int iHealth;
	if (Boss.IsBreakable && entity == view_as<CBossBreakable>(Boss).iBreakableEnt)
		iHealth = GetEntProp(entity, Prop_Data, "m_iHealth");
	else if (Boss.IsCounter && entity == view_as<CBossCounter>(Boss).iCounterEnt)
		iHealth = GetCounterHealth(entity, view_as<CConfigCounter>(Boss.dConfig).bCounterReverse);
	else
		return;             // an hpbar's health is several entities: only the frame's reading knows it

	iHealth += Boss.dConfig.iOffset;
	Boss.SetInt("iPsHealth", iHealth > 0 ? iHealth : 0);
}

/**
 * The health the boss ended the fight with.
 *
 * BossHP calls a boss dead when its health is 0, when its `killtrigger` delay ran out or when its entity is gone, and
 * reads the last one as 0 health too. A boss the map removes at 80% of its health was not beaten, and this says so.
 */
int PS_HealthLeft(CBoss Boss)
{
	int iHealth = Boss.iHealth;

	int iEntities[3];
	if (iHealth <= 0 && GetBossEntities(Boss, iEntities) > 0 && !IsValidEntity(iEntities[0]))
	{
		iHealth = Boss.iLastHealth;
		int iReported = Boss.GetInt("iPsHealth", iHealth);
		if (iReported < iHealth)
			iHealth = iReported;
	}

	if (iHealth < 0)
		return 0;
	return iHealth > Boss.iBaseHealth ? Boss.iBaseHealth : iHealth;
}

/**
 * One hit on a boss, from Hits_Add(): the one place every hit goes through, whatever reported it - an entity
 * output, a hurttrigger, the health of a breakable boss. `iAmount` is what the hits table counts, so the
 * damage of a breakable boss and 1 per hit of a counter one, which is why `hits` travels beside it.
 *
 * It is added to the boss rather than sent: a human emptying a P90 into a boss is sixty health changes a
 * second, and one event per change would be sixty events, sixty rows and sixty passes of every rule.
 */
void PS_OnBossHit(CBoss Boss, int client, int iAmount)
{
	// sm_bosshp_pulsestats 0 turns ALL of it off, the AFK hint included, and without a core this is the whole cost
	if (!PS_Ready() || client < 1 || client > MaxClients || iAmount <= 0)
		return;

	// shooting a boss from one chokepoint changes neither a button nor an angle, so the core's input check
	// calls that AFK: hitting the boss is what says otherwise (the native is older than PulseStatsEvent.Send)
	if (IsClientInGame(client) && !IsFakeClient(client))
		PulseStats_MarkClientActive(client);

	// not a boss fight for PulseStats (PS_BossName): nothing of it is ever sent, so nothing is added up
	if (!Boss.dConfig.bPulseStats)
		return;

	// how hard the boss was to take down is about the boss, so it is counted below MinPlayers too, like boss_dead
	Boss.SetInt("iPsHits", Boss.GetInt("iPsHits", 0) + 1);

	// nothing is being counted: not even added up, or the first flush after the minimum is reached
	// would carry damage dealt before it
	if (!PS_Points("boss_damage"))
		return;

	int iDamage[MAXPLAYERS + 1];
	int iHits[MAXPLAYERS + 1];
	PS_GetPending(Boss, iDamage, iHits);
	iDamage[client] += iAmount;
	iHits[client]++;
	PS_SetPending(Boss, iDamage, iHits);
	g_bPsPending = true;
}

void PS_OnBossDead(CBoss Boss)
{
	if (!PS_Ready())
		return;

	char sName[PS_BOSS_NAME];
	if (!PS_BossName(Boss, sName, sizeof(sName)))
		return;

	// a boss beaten before it was ever processed - a one-hit counter boss, one killed by its map's own
	// trigger the frame it appeared - still fought: the fight is opened here rather than lost
	PS_PushStart(Boss, sName);

	// the fight's damage belongs to the fight, so it goes before the kill the pack rewards
	PS_FlushBoss(Boss, sName);

	// no boss_start went out (its name, a frame the core was gone): no fight for the daemon to end
	if (Boss.GetBool("bPsStarted", false))
	{
		PulseStatsEvent dead = new PulseStatsEvent("boss_dead");
		dead.SetString("boss", sName);
		dead.SetString("map", g_sPsMap);
		// the humans are the side that killed it: the pack's reward for everybody on it hangs off this role
		dead.SetString("team", "humans");
		dead.SetInt("humans_count", Boss.GetInt("iPsHumans", 0));
		dead.SetInt("zombies_count", Boss.GetInt("iPsZombies", 0));

		int iHits[MAXPLAYERS + 1], aClients[MAXPLAYERS], iDealt;
		int iHitters = PS_GetHitters(Boss, iHits, aClients, iDealt);
		PS_SetResult(dead, Boss, iHitters, iDealt);
		dead.Send();

		PS_PushFightEnd(Boss, sName);
	}
}

/** One boss_fight_end per hitter, in the plugin's own ranking: that order IS the rank it is given. */
void PS_PushFightEnd(CBoss Boss, const char[] sName)
{
	if (!PS_Points("boss_fight_end")) // a podium of hitters is points
		return;

	int iHits[MAXPLAYERS + 1], aClients[MAXPLAYERS], iDealt;
	int iCount = PS_GetHitters(Boss, iHits, aClients, iDealt);
	for (int i = 0; i < iCount; i++)
	{
		int client = aClients[i];
		if (!IsValidClient(client, g_cvIgnoreBots.BoolValue))
			continue;

		PulseStatsEvent fight = new PulseStatsEvent("boss_fight_end");
		if (!fight.SetClient("attacker", client))
		{
			fight.Cancel();
			continue;
		}
		fight.SetString("boss", sName);
		fight.SetString("map", g_sPsMap);
		fight.SetInt("humans_count", Boss.GetInt("iPsHumans", 0));
		fight.SetInt("zombies_count", Boss.GetInt("iPsZombies", 0));
		fight.SetInt("rank", i + 1);
		// in `unit`, like the top hits on screen: the damage for a breakable
		fight.SetInt("hits", iHits[client]);
		fight.SetFloat("share", float(iHits[client]) / float(iDealt));
		PS_SetResult(fight, Boss, iCount, iDealt);
		fight.Send();
	}
}

/**
 * The humans failed: the round ended with the zombies winning while a boss was still standing.
 *
 * One boss_win per boss of the round that is still there and whose fight began (boss_start went out): a boss
 * whose health was never read never became a fight, and the zombies cannot have won one the daemon was never
 * told about. A beaten boss is out of g_aBoss already (BossRemove).
 *
 * Called from the plugin's own round_end handler rather than from a hook of its own, because that handler
 * resets the bosses - and the damage of the round's last seconds is still pending on them.
 */
void PS_OnRoundEnd(Event event)
{
	// the round's damage belongs to the round period pulsestats_zombie's round_end closes
	PS_Flush();
	if (event.GetInt("winner") != PS_TEAM_ZOMBIES || !PS_Ready() || !g_aBoss)
		return;

	for (int i = 0; i < g_aBoss.Length; i++)
	{
		CBoss Boss = g_aBoss.Get(i);
		char sName[PS_BOSS_NAME];
		if (!Boss.bActive || !Boss.GetBool("bPsStarted", false) || !PS_BossName(Boss, sName, sizeof(sName)))
			continue;

		PulseStatsEvent win = new PulseStatsEvent("boss_win");
		win.SetString("boss", sName);
		win.SetString("map", g_sPsMap);
		win.SetString("team", "zombies");
		win.SetInt("humans_count", Boss.GetInt("iPsHumans", 0));
		win.SetInt("zombies_count", Boss.GetInt("iPsZombies", 0));

		int iHits[MAXPLAYERS + 1], aClients[MAXPLAYERS], iDealt;
		int iHitters = PS_GetHitters(Boss, iHits, aClients, iDealt);
		PS_SetResult(win, Boss, iHitters, iDealt);
		win.Send();
	}
}

// --------------------------------------------------------------------------------------------------
// What the boss does to the humans
// --------------------------------------------------------------------------------------------------
/**
 * The boss whose fight is on: the last one of g_aBoss whose fight began. Null outside of any fight.
 */
CBoss PS_FightingBoss(char[] sName, int maxlen)
{
	if (!g_aBoss)
		return null;

	for (int i = g_aBoss.Length - 1; i >= 0; i--)
	{
		CBoss Boss = g_aBoss.Get(i);
		if (Boss.bActive && Boss.GetBool("bPsStarted", false) && PS_BossName(Boss, sName, maxlen))
			return Boss;
	}
	return null;
}

/**
 * The boss's kill: a human died to an attacker that is not a player while a fight was on.
 *
 * A boss kills through a trigger_hurt, a laser or a point_hurt of its own map, none of which BossHP owns, so
 * there is no inflictor to recognise: what is read is the death itself. Its attacker is 0 for anything that is
 * not a player. A player as the attacker is never the boss: a zombie (and ZR's infection is no death of a
 * human anyway) or the human themselves - a suicide or an admin's slay is attacker == victim.
 */
void PS_Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
	int victim = GetClientOfUserId(event.GetInt("userid"));
	if (victim < 1 || victim > MaxClients || !IsClientInGame(victim))
		return;
	if (GetClientOfUserId(event.GetInt("attacker")) != 0)            // a player killed them, maybe themselves
		return;
	// a human, and still dead: the fake clients BossHP kills for its top hits are terrorists
	if (GetClientTeam(victim) != PS_TEAM_HUMANS || IsPlayerAlive(victim))
		return;
	// before the bosses are walked and named: without a core (or below MinPlayers) a death costs nothing more
	if (!PS_Points("boss_kill"))
		return;

	char sName[PS_BOSS_NAME];
	if (PS_FightingBoss(sName, sizeof(sName)) == null)
		return;

	PulseStatsEvent kill = new PulseStatsEvent("boss_kill");
	if (!kill.SetClient("victim", victim))
	{
		kill.Cancel();
		return;
	}
	kill.SetString("boss", sName);
	kill.SetString("map", g_sPsMap);
	kill.SetString("team", "humans");
	kill.Send();
}

// --------------------------------------------------------------------------------------------------
// The batches
// --------------------------------------------------------------------------------------------------
void PS_GetPending(CBoss Boss, int iDamage[MAXPLAYERS + 1], int iHits[MAXPLAYERS + 1])
{
	if (!Boss.GetArray("aPsDamage", iDamage, sizeof(iDamage)))
	{
		for (int i = 0; i < sizeof(iDamage); i++)
			iDamage[i] = 0;
	}
	if (!Boss.GetArray("aPsHits", iHits, sizeof(iHits)))
	{
		for (int i = 0; i < sizeof(iHits); i++)
			iHits[i] = 0;
	}
}

void PS_SetPending(CBoss Boss, const int iDamage[MAXPLAYERS + 1], const int iHits[MAXPLAYERS + 1])
{
	Boss.SetArray("aPsDamage", iDamage, sizeof(iDamage));
	Boss.SetArray("aPsHits", iHits, sizeof(iHits));
}

/** Send what is pending: for every client (0), or for one of them. */
void PS_Flush(int client = 0)
{
	// nothing was added up since the last flush - always the case without a core, PS_OnBossHit returns first
	if (!g_bPsPending)
		return;
	if (client == 0)
		g_bPsPending = false;      // one client's flush leaves the others' damage pending

	if (g_aBoss)
	{
		for (int i = 0; i < g_aBoss.Length; i++)
		{
			CBoss Boss = g_aBoss.Get(i);
			char sName[PS_BOSS_NAME];
			if (PS_BossName(Boss, sName, sizeof(sName)))
				PS_FlushBoss(Boss, sName, client);
		}
	}

}

void PS_FlushBoss(CBoss Boss, const char[] sName, int client = 0)
{
	int iDamage[MAXPLAYERS + 1];
	int iHits[MAXPLAYERS + 1];
	PS_GetPending(Boss, iDamage, iHits);

	bool bChanged = false;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (iHits[i] <= 0 || (client > 0 && i != client))
			continue;

		if (PS_Ready())
		{
			// somebody hit it, so it is a fight whatever its health reads as: the start goes first, because a
			// boss_damage for a boss the daemon has no fight for is damage nothing began
			PS_PushStart(Boss, sName);
			PS_PushBossDamage(sName, i, iDamage[i], iHits[i]);
		}
		iDamage[i] = 0;
		iHits[i] = 0;
		bChanged = true;
	}
	if (bChanged)
		PS_SetPending(Boss, iDamage, iHits);
}

void PS_PushBossDamage(const char[] sName, int client, int iDamage, int iHits)
{
	PulseStatsEvent hit = new PulseStatsEvent("boss_damage");
	if (!hit.SetClient("attacker", client))
	{
		hit.Cancel();
		return;
	}
	hit.SetString("boss", sName);
	hit.SetString("map", g_sPsMap);
	hit.SetString("team", "humans");
	hit.SetInt("damage", iDamage);
	hit.SetInt("hits", iHits);
	hit.Send();     // what was added up: PS_OnBossHit had the say
}

public Action PS_Timer_Flush(Handle timer)
{
	PS_Flush();
	// re-read every time: a changed sm_bosshp_pulsestats_interval takes effect on the next flush
	CreateTimer(g_cvPsInterval.FloatValue, PS_Timer_Flush);
	return Plugin_Stop;
}

// --------------------------------------------------------------------------------------------------
// Helpers
// --------------------------------------------------------------------------------------------------
/**
 * "<map>_<the boss's name in its config>": one entity per boss of a map, not one per map.
 *
 * `GetName` is CHECKED here, and that is the repair this file was waiting for. SourcePawn does not
 * clear a local array, so a config that carries no name left the buffer holding whatever the last call left
 * on the stack: unterminated, and not even text. That went into the JSON of boss_start, where it either took
 * the plugin down on the read looking for a terminator - inside the boss's initialization, in the frame the
 * fight began, which is exactly when a server was seen to go - or reached the daemon as a target_name nothing
 * can resolve. Either way the fight was never counted.
 *
 * The map is the name a person uses for it: `GetCurrentMap` on a workshop server answers
 * "workshop/3070321923/ze_fapescape_rote_v1_3", and that plus a boss name is past the 128 characters the
 * daemon accepts for a target_name (PS_BOSS_NAME), so every fight on a workshop map was refused on arrival.
 * A map served the usual way has no directory in its name and comes out of this untouched, so the bosses
 * already in the database keep theirs.
 */
bool PS_BossName(CBoss Boss, char[] buffer, int maxlen)
{
	buffer[0] = '\0';

	// the one gate every event goes through: a boss whose config has `pulsestats` 0 (the default of a
	// multitrigger boss) gets no boss_start, so no damage, kill, death, win or ranking either
	if (!Boss.dConfig.bPulseStats)
		return false;

	char sName[64];
	sName[0] = '\0';
	if (!Boss.dConfig.GetName(sName, sizeof(sName)) || !sName[0] || !g_sPsMap[0])
		return false;

	char sMap[PLATFORM_MAX_PATH];
	if (!GetMapDisplayName(g_sPsMap, sMap, sizeof(sMap)) || !sMap[0])
		strcopy(sMap, sizeof(sMap), g_sPsMap);

	FormatEx(buffer, maxlen, "%s_%s", sMap, sName);
	return buffer[0] != '\0';
}

/**
 * Tells the daemon what the boss is called: its target_name stays "<map>_<boss>" (one entity per boss of a map),
 * its display_name is the boss's own name from its config, without the map's, which is what the panel and the
 * game show.
 *
 * A `push entity` without `overwrite`: a boss the daemon already has keeps a display name somebody gave it in
 * the panel, and one that never had a name (every boss an event created) gets this one. Sent with every
 * boss_start rather than once, so a boss whose declaration was lost while the daemon was unreachable is named
 * at its next fight.
 */
void PS_DeclareBoss(CBoss Boss, const char[] sName)
{
	if (!g_bPsJson)
		return;                                // an older core: the boss is named after its target_name

	char sDisplay[64];
	sDisplay[0] = '\0';
	if (!Boss.dConfig.GetName(sDisplay, sizeof(sDisplay)) || !sDisplay[0])
		return;

	PulseStatsJson push = new PulseStatsJson();
	push.SetString("type", "entity");
	push.SetString("entity_type", "boss");
	push.SetString("target_name", sName);
	push.SetString("display_name", sDisplay);
	PulseStats_SendJson("push", push);
}

void PS_CountTeams(int &humans, int &zombies)
{
	humans = 0;
	zombies = 0;
	for (int client = 1; client <= MaxClients; client++)
	{
		if (!IsClientInGame(client) || !IsPlayerAlive(client))
			continue;

		if (GetClientTeam(client) == PS_TEAM_HUMANS)
			humans++;
		else if (GetClientTeam(client) == PS_TEAM_ZOMBIES)
			zombies++;
	}
}

#else // !_pulsestats_included: built without PulseStats, the calls from the rest of the plugin do nothing

void PS_OnPluginStart() {}
void PS_UpdateAvailability() {}

void PS_OnLibraryChanged(const char[] name)
{
	#pragma unused name
}

void PS_OnMapStart() {}
void PS_OnMapEnd() {}
void PS_OnRoundStart() {}

void PS_OnClientDisconnect(int client)
{
	#pragma unused client
}

void PS_OnRoundEnd(Event event)
{
	#pragma unused event
}

void PS_OnBossInitialized(CBoss Boss)
{
	#pragma unused Boss
}

void PS_OnBossProcessed(CBoss Boss)
{
	#pragma unused Boss
}

void PS_OnBossHit(CBoss Boss, int client, int iAmount)
{
	#pragma unused Boss
	#pragma unused client
	#pragma unused iAmount
}

void PS_OnBossDead(CBoss Boss)
{
	#pragma unused Boss
}

void PS_OnBossHealth(CBoss Boss, int entity)
{
	#pragma unused Boss
	#pragma unused entity
}

#endif
