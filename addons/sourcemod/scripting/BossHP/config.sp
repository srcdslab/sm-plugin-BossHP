// Map config: configs/bosshp/<map>.cfg (or <map>_override.cfg), one section per boss

char g_sConfigLoaded[PLATFORM_MAX_PATH];

void Config_OnPluginStart()
{
	RegAdminCmd("sm_bosshp_reload", Command_ReloadConfig, ADMFLAG_CONFIG, "Reload the BossHP Map Config File.");
	RegAdminCmd("sm_bosshp", Command_IsConfigLoaded, ADMFLAG_GENERIC, "Check if the BossHP Map Config File is loaded.");
}

public Action Command_IsConfigLoaded(int client, int args)
{
	if (!g_bConfigLoaded)
		CReplyToCommand(client, CHAT_PREFIX ... "%t", "Config Not Loaded");
	else
	{
		if (!g_bConfigError)
			CReplyToCommand(client, CHAT_PREFIX ... "%t", "Config Loaded");
		else
			CReplyToCommand(client, CHAT_PREFIX ... "%t", "Config Loaded With Errors");

		if (CheckCommandAccess(client, "sm_bosshp", ADMFLAG_ROOT))
			CReplyToCommand(client, CHAT_PREFIX ... "%t", "Current Config", g_sConfigLoaded);
	}

	return Plugin_Handled;
}

public Action Command_ReloadConfig(int client, int args)
{
	Config_Load(true);
	ReplyToCommand(client, CONSOLE_PREFIX ... "%t", "Config Reloaded");
	return Plugin_Handled;
}

void Config_Cleanup()
{
	if (!g_aConfig)
		return;

	for (int i = 0; i < g_aConfig.Length; i++)
	{
		CConfig Config = g_aConfig.Get(i);
		delete Config;
	}
	delete g_aConfig;
}

// Path of the map config, the override is used first and both are also searched in lowercase
bool Config_FindFile(char[] sPath, int iMaxLen)
{
	char sMapName[PLATFORM_MAX_PATH], sMapNameLower[PLATFORM_MAX_PATH];
	GetCurrentMap(sMapName, sizeof(sMapName));
	String_ToLower(sMapName, sMapNameLower, sizeof(sMapNameLower));

	static const char sFormats[][] = { "configs/bosshp/%s_override.cfg", "configs/bosshp/%s.cfg" };

	for (int i = 0; i < sizeof(sFormats); i++)
	{
		BuildPath(Path_SM, sPath, iMaxLen, sFormats[i], sMapName);
		if (FileExists(sPath))
			return true;

		BuildPath(Path_SM, sPath, iMaxLen, sFormats[i], sMapNameLower);
		if (FileExists(sPath))
			return true;
	}

	return false;
}

// bHookExisting: hook the triggers of the entities that already exist (late load, reload)
void Config_Load(bool bHookExisting = false)
{
	// Bosses keep a reference to their config, they are removed with it
	Bosses_Cleanup();
	Config_Cleanup();

	g_bConfigLoaded = false;
	g_bConfigError = false;

	char sConfigFile[PLATFORM_MAX_PATH];
	if (!Config_FindFile(sConfigFile, sizeof(sConfigFile)))
	{
		if (g_cvVerboseLog.IntValue > 0)
			LogMessage("No mapconfig: \"%s\"", sConfigFile);
		return;
	}

	KeyValues KvConfig = new KeyValues("bosses");
	if (!KvConfig.ImportFromFile(sConfigFile))
	{
		LogMessage("Unable to load config: \"%s\"", sConfigFile);
		delete KvConfig;
		return;
	}

	g_bConfigLoaded = true;
	strcopy(g_sConfigLoaded, sizeof(g_sConfigLoaded), sConfigFile);
	if (g_cvVerboseLog.IntValue > 0)
		LogMessage("Loaded mapconfig: \"%s\"", sConfigFile);

	if (!KvConfig.GotoFirstSubKey())
	{
		delete KvConfig;
		g_bConfigError = true;
		LogError("GotoFirstSubKey() failed!");
		return;
	}

	g_aConfig = new ArrayList();

	do
	{
		CConfig Config = Config_Parse(KvConfig);
		if (Config == null)
		{
			g_bConfigError = true;
			continue;
		}

		g_aConfig.Push(Config);
	} while (KvConfig.GotoNextKey(false));

	delete KvConfig;

	if (!g_aConfig.Length)
	{
		delete g_aConfig;
		g_bConfigError = true;
		LogError("Empty mapconfig: \"%s\"", sConfigFile);
		return;
	}

	Bosses_Reset();

	if (bHookExisting)
		Triggers_HookExisting();
}

// Parses the current section, returns null (and logs why) when it is invalid
CConfig Config_Parse(KeyValues KvConfig)
{
	char sSection[64];
	KvConfig.GetSectionName(sSection, sizeof(sSection));

	char sName[64];
	KvConfig.GetString("name", sName, sizeof(sName));
	if (!sName[0])
	{
		LogError("Could not find \"name\" in \"%s\"", sSection);
		return null;
	}

	// Prevent error and bad display
	ReplaceString(sName, sizeof(sName), "%", "");

	// Read the method keyvalues once, used to infer "method" and "trigger" when they are not set
	char sBreakable[64], sCounter[64], sIterator[64];
	KvConfig.GetString("breakable", sBreakable, sizeof(sBreakable));
	KvConfig.GetString("counter", sCounter, sizeof(sCounter));
	KvConfig.GetString("iterator", sIterator, sizeof(sIterator));

	char sMethod[64];
	KvConfig.GetString("method", sMethod, sizeof(sMethod));
	if (!sMethod[0])
	{
		if (sBreakable[0] && sCounter[0])
		{
			LogError("Both \"breakable\" and \"counter\" are set in \"%s\", cannot infer \"method\"", sSection);
			return null;
		}

		if (sBreakable[0])
			strcopy(sMethod, sizeof(sMethod), "breakable");
		else if (sCounter[0])
			strcopy(sMethod, sizeof(sMethod), sIterator[0] ? "hpbar" : "counter");
		else
		{
			LogError("Could not find \"method\" in \"%s\" and could not infer it (missing \"breakable\", or \"counter\" with optional \"iterator\")", sSection);
			return null;
		}
	}

	char sTriggers[BossTrigger_Count][64], sOutputs[BossTrigger_Count][64];
	float fDelays[BossTrigger_Count];

	for (BossTrigger iType = BossTrigger_Spawn; iType < BossTrigger_Count; iType++)
	{
		if (!Config_ParseTrigger(KvConfig, sSection, iType, sTriggers[iType], sizeof(sTriggers[]), sOutputs[iType], sizeof(sOutputs[]), fDelays[iType]))
			return null;
	}

	// Without "trigger", the boss is created when its breakable is hit or its counter changes
	if (!sTriggers[BossTrigger_Spawn][0])
	{
		if (strcmp(sMethod, "breakable", false) == 0 && sBreakable[0])
		{
			strcopy(sTriggers[BossTrigger_Spawn], sizeof(sTriggers[]), sBreakable);
			strcopy(sOutputs[BossTrigger_Spawn], sizeof(sOutputs[]), "OnTakeDamage");
		}
		else if ((strcmp(sMethod, "counter", false) == 0 || strcmp(sMethod, "hpbar", false) == 0) && sCounter[0])
		{
			strcopy(sTriggers[BossTrigger_Spawn], sizeof(sTriggers[]), sCounter);
			strcopy(sOutputs[BossTrigger_Spawn], sizeof(sOutputs[]), "OutValue");
		}
		else
		{
			LogError("Could not find \"trigger\" in \"%s\" and could not infer it (missing \"breakable\" or \"counter\")", sSection);
			return null;
		}
	}

	CConfig Config = null;

	if (strcmp(sMethod, "breakable", false) == 0)
	{
		if (!Config_RequireString(sSection, "breakable", sBreakable))
			return null;

		char sScriptHealth[64];
		KvConfig.GetString("scripthealth", sScriptHealth, sizeof(sScriptHealth));
		if (sScriptHealth[0] && !IsValidScriptVariable(sScriptHealth))
		{
			LogError("Invalid \"scripthealth\"(%s) in \"%s\"", sScriptHealth, sSection);
			return null;
		}

		CConfigBreakable BreakableConfig = new CConfigBreakable();
		BreakableConfig.SetBreakable(sBreakable);
		BreakableConfig.SetScriptHealth(sScriptHealth);

		Config = view_as<CConfig>(BreakableConfig);
	}
	else if (strcmp(sMethod, "counter", false) == 0)
	{
		if (!Config_RequireString(sSection, "counter", sCounter))
			return null;

		CConfigCounter CounterConfig = new CConfigCounter();
		CounterConfig.SetCounter(sCounter);

		Config = view_as<CConfig>(CounterConfig);
	}
	else if (strcmp(sMethod, "hpbar", false) == 0)
	{
		if (!Config_RequireString(sSection, "iterator", sIterator) ||
			!Config_RequireString(sSection, "counter", sCounter))
			return null;

		// "backup" is optional: without it, each iterator step is worth the counter's range
		char sBackup[64];
		KvConfig.GetString("backup", sBackup, sizeof(sBackup));

		CConfigHPBar HPBarConfig = new CConfigHPBar();
		HPBarConfig.SetIterator(sIterator);
		HPBarConfig.SetCounter(sCounter);
		HPBarConfig.SetBackup(sBackup);

		Config = view_as<CConfig>(HPBarConfig);
	}
	else
	{
		LogError("Invalid \"method\"(%s) in \"%s\"", sMethod, sSection);
		return null;
	}

	Config.SetName(sName);
	Config.bMultiTrigger = view_as<bool>(KvConfig.GetNum("multitrigger", 0));
	// A multitrigger boss is most often an NPC the map respawns all round long (251 "Drone" deaths in one map
	// of ze_resonance_a1): not a boss fight for PulseStats unless its config says so.
	Config.bPulseStats = view_as<bool>(KvConfig.GetNum("pulsestats", Config.bMultiTrigger ? 0 : 1));
	Config.bNameFixup = view_as<bool>(KvConfig.GetNum("namefixup", 0));
	Config.bIgnore = view_as<bool>(KvConfig.GetNum("ignore_on_boss_hits", 0));
	Config.bShowBeaten = view_as<bool>(KvConfig.GetNum("showbeaten", 1));
	Config.bShowHealth = view_as<bool>(KvConfig.GetNum("showhealth", 1));
	Config.fTimeout = KvConfig.GetFloat("timeout", -1.0);
	Config.iOffset = KvConfig.GetNum("offset", 0);

	for (BossTrigger iType = BossTrigger_Spawn; iType < BossTrigger_Count; iType++)
	{
		if (sTriggers[iType][0])
			SetConfigTrigger(Config, iType, sTriggers[iType], sOutputs[iType], fDelays[iType]);
	}

	return Config;
}

bool Config_RequireString(const char[] sSection, const char[] sKey, const char[] sValue)
{
	if (sValue[0])
		return true;

	LogError("Could not find \"%s\" in \"%s\"", sKey, sSection);
	return false;
}

// Parses "<entity>:<output>[:<delay>]", sTrigger stays empty when the key is not set
bool Config_ParseTrigger(KeyValues KvConfig, const char[] sSection, BossTrigger iType, char[] sTrigger, int iTriggerLen, char[] sOutput, int iOutputLen, float &fDelay)
{
	fDelay = 0.0;
	sTrigger[0] = '\0';
	sOutput[0] = '\0';

	char sValue[64 * 2];
	KvConfig.GetString(g_sTriggerKeys[iType], sValue, sizeof(sValue));
	if (!sValue[0])
		return true;

	int iDelim = FindCharInString(sValue, ':');
	if (iDelim == -1)
	{
		LogError("Delimiter ':' not found in \"%s\"(%s) in \"%s\"", g_sTriggerKeys[iType], sValue, sSection);
		return false;
	}
	sValue[iDelim] = '\0';

	// A hurttrigger reports every hit, it has no delay
	if (iType != BossTrigger_Hurt)
	{
		int iDelayDelim = FindCharInString(sValue[iDelim + 1], ':');
		if (iDelayDelim != -1)
		{
			iDelayDelim += iDelim + 1;
			fDelay = StringToFloat(sValue[iDelayDelim + 1]);
			sValue[iDelayDelim] = '\0';
		}
	}

	strcopy(sTrigger, iTriggerLen, sValue);
	strcopy(sOutput, iOutputLen, sValue[iDelim + 1]);
	return true;
}

// Only allow plain identifiers since the name is injected into a VScript snippet
bool IsValidScriptVariable(const char[] sVariable)
{
	for (int i = 0; sVariable[i]; i++)
	{
		if (!IsCharAlpha(sVariable[i]) && sVariable[i] != '_' && (i == 0 || !IsCharNumeric(sVariable[i])))
			return false;
	}

	return sVariable[0] != '\0';
}
