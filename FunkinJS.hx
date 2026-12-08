package psychlua;

import backend.ScriptContext;

#if JS_ALLOWED
import backend.QuickJS;
import backend.Song;
import backend.Highscore;
import backend.WeekData;
import backend.StageData;
import backend.InputCompat;
import backend.MenuUI;
import backend.Language;
import mobile.PianoKeys;
#if ACHIEVEMENTS_ALLOWED
import backend.Achievements;
#end
import debug.FPSCounter;

import flixel.FlxBasic;
import flixel.FlxG;
import flixel.FlxObject;
import flixel.FlxState;
import flixel.graphics.FlxGraphic;
import flixel.input.gamepad.FlxGamepad;
import flixel.text.FlxText.FlxTextAlign;
import flixel.util.FlxSave;

import objects.Note;
import objects.NoteSplash;
import objects.StrumNote;
import objects.VideoSprite;

import states.MainMenuState;
import states.MainMenuState.MainMenuColumn;
import states.CustomMenuState;
import states.TitleState;
import states.StoryMenuState;
import states.FreeplayState;

import substates.PauseSubState;
import substates.GameOverSubstate;

import psychlua.LuaUtils;
import psychlua.ModchartSprite;
import psychlua.CustomSubstate;

import cutscenes.DialogueBoxPsych;

import openfl.display.BlendMode;
import openfl.display.BitmapData;
import openfl.utils.Assets;

import flixel.graphics.frames.FlxAtlasFrames;

import haxe.Json;

/**
 * JavaScript counterpart of `FunkinLua`.
 *
 * Every script owns its own QuickJS context; the game API is exposed as plain
 * global functions (`setProperty`, `makeLuaSprite`, `playSound`, ...) that are
 * generated from the Haxe dispatch table below, so the list of callbacks in
 * `registerCoreFunctions()` is the single source of truth for the API.
 *
 * Function names and semantics mirror FunkinLua on purpose: a mod that only
 * uses the documented Psych API can be ported by renaming the file extension
 * and replacing Lua tables with JavaScript arrays/objects.
 */
class FunkinJS
{
	/** Shared across every script, mirrors FunkinLua.customFunctions. */
	public static var customFunctions:Map<String, Array<Dynamic>->Dynamic> = new Map<String, Array<Dynamic>->Dynamic>();

	public static var lastCalledScript:FunkinJS = null;

	public var scriptName:String = '';
	public var modFolder:String = null;

	/**
	 * Path the script was loaded from, with `\` normalized to `/`
	 * (e.g. `/storage/emulated/0/.QJsEngine/mods/MyMod/scripts/main.js`).
	 */
	public var scriptPath:String = '';

	/** Folder that contains the script, always ends with a slash ('' if unknown). */
	public var scriptDirectory:String = '';

	/** Root of the mod the script belongs to, always ends with a slash ('' if none). */
	public var modRoot:String = '';

	public var closed:Bool = false;

	/**
	 * Crash guard state.
	 *
	 * A broken mod script used to be able to keep the engine busy forever: it was
	 * called again on every single event, and an exception thrown by one of the
	 * API functions escaped the call and reached the frame's caller (which ends in
	 * the "uncaught error" handler). Both are bounded per script now.
	 */
	var disabled:Bool = false;
	var runtimeErrors:Int = 0;
	var slowCalls:Int = 0;
	static inline var MAX_RUNTIME_ERRORS:Int = 25;
	static inline var MAX_SLOW_CALLS:Int = 3;
	static inline var SLOW_CALL_MS:Float = 250;

	public var engine:QuickJS = null;
	public var callbacks:Map<String, Array<Dynamic>->Dynamic> = new Map<String, Array<Dynamic>->Dynamic>();
	public var lastCalledFunction:String = '';

	/** JS `debugPrint` also shows on screen when this is enabled (setDebugMode). */
	public var debugMode:Bool = false;

	/** Depth of native callbacks currently running (see close()). */
	var nativeDepth:Int = 0;
	/** onDestroy may be asked for by close() and by PlayState.destroy(), fire it once. */
	var destroyFired:Bool = false;

	public function new(scriptName:String, ?source:String = null)
	{
		this.scriptName = scriptName.trim();
		CrashLog.step('JS: creating script ' + this.scriptName);

		modFolder = resolveModFolder(this.scriptName);
		setupScriptPaths();

		engine = new QuickJS();
		engine.onNative = handleNative;
		CrashLog.step('JS: QuickJS context created for ' + this.scriptName);

		var game:PlayState = PlayState.instance;
		if (game != null) game.jsArray.push(this);

		registerCoreFunctions();
		setupVariables();
		installWrappers();
		CrashLog.step('JS: script API installed for ' + this.scriptName);

		var code:String = source;
		if (code == null)
		{
			try code = Paths.getTextFromFile(this.scriptName)
			catch (e:Dynamic) code = null;
		}

		if (code == null)
		{
			scriptError('Could not read the script file (missing or unreadable).');
			return;
		}

		CrashLog.step('JS: evaluating ' + this.scriptName + ' (' + code.length + ' bytes)');
		var result = engine.eval(code, this.scriptName);
		if (!result.ok) scriptError(result.error);
		CrashLog.step('JS: evaluation done for ' + this.scriptName + (result.ok ? '' : ' (with errors)'));
	}

	/** Calls a global function declared by the script. */
	public function call(funcToCall:String, args:Array<Dynamic> = null):Dynamic
	{
		if (closed || disabled || engine == null) return LuaUtils.Function_Continue;
		if (!engine.hasFunction(funcToCall)) return LuaUtils.Function_Continue;

		// See FunkinLua.call(): every callback runs inside its script's tag
		// namespace so two mods cannot overwrite each other's objects.
		ScriptContext.push(scriptName);

		var value:Dynamic = LuaUtils.Function_Continue;
		var start:Float = haxe.Timer.stamp();

		try
		{
			value = callInternal(funcToCall, args);
		}
		catch (e:Dynamic)
		{
			// An exception raised by one of the API functions used to be rethrown
			// here, and from there it travelled up into the frame - one bad script
			// call could take the whole song down. It is logged and swallowed now.
			scriptError('EXCEPTION (' + funcToCall + '): ' + Std.string(e));
		}

		ScriptContext.pop();

		var took:Float = (haxe.Timer.stamp() - start) * 1000;
		if (took > SLOW_CALL_MS) noteSlowCall(funcToCall, took);

		return value;
	}

	/**
	 * A script that blocks a whole frame is a script that is about to freeze the
	 * game; three of those and it is switched off for this song.
	 */
	function noteSlowCall(func:String, ms:Float):Void
	{
		slowCalls++;
		CrashLog.warn('[JS] ' + scriptName + '::' + func + ' blocked the frame for ' + Std.int(ms) + 'ms');

		if (slowCalls >= MAX_SLOW_CALLS)
			disable('it keeps blocking the frame');
	}

	/** Stops calling a broken script (its context is closed on the next frame). */
	function disable(reason:String):Void
	{
		if (closed || disabled) return;

		disabled = true;
		CrashLog.warn('[JS] disabling ' + scriptName + ': ' + reason
			+ ' (errors=' + runtimeErrors + ', slowCalls=' + slowCalls + ')');

		// close() may be running inside a native callback, so it defers the actual
		// teardown by itself; the timer just makes sure it happens even when the
		// failure came from a plain (non native) call.
		try new flixel.util.FlxTimer().start(0.01, function(_) close())
		catch (e:Dynamic) {}
	}

	function callInternal(funcToCall:String, args:Array<Dynamic>):Dynamic
	{
		lastCalledFunction = funcToCall;
		lastCalledScript = this;

		var result = engine.call(funcToCall, args);
		if (!result.ok)
		{
			scriptError('ERROR ($funcToCall): ${result.error}');
			return LuaUtils.Function_Continue;
		}

		var value:Dynamic = result.value;
		if (value == null) return LuaUtils.Function_Continue;
		return value;
	}

	public function hasFunction(funcToCall:String):Bool
	{
		return !closed && !disabled && engine != null && engine.hasFunction(funcToCall);
	}

	/** Defines a global variable inside the script context. */
	public function set(variable:String, arg:Dynamic):Void
	{
		if (closed || engine == null) return;
		engine.setGlobal(variable, arg);
	}

	/** Reads a global variable from the script context. */
	public function get(variable:String):Dynamic
	{
		if (closed || engine == null) return null;
		return engine.getGlobal(variable);
	}

	/** Calls onDestroy once, no matter who tears the script down. */
	public function callDestroy():Void
	{
		if (destroyFired) return;
		destroyFired = true;
		if (!closed && engine != null && engine.hasFunction('onDestroy')) call('onDestroy');
	}

	public function close():Void
	{
		if (closed) return;
		callDestroy();

		if (nativeDepth > 0)
		{
			// close() was called from inside a QuickJS -> Haxe callback. Destroying
			// the context now would free the stack that is still executing, which
			// crashes the app, so let the engine die on the next frame instead.
			closed = true;
			callbacks.clear();

			var engineToClose:QuickJS = engine;
			engine = null;
			if (engineToClose != null)
			{
				new FlxTimer().start(0.01, function(tmr:FlxTimer) engineToClose.close());
			}
			return;
		}

		closed = true;
		callbacks.clear();
		if (engine != null)
		{
			engine.close();
			engine = null;
		}
	}

	// --- registration --------------------------------------------------------

	function addFunction(name:String, fn:Array<Dynamic>->Dynamic):Void
	{
		callbacks.set(name, fn);
	}

	/** Alias kept for parity with FunkinLua.addLocalCallback(). */
	inline function addLocalCallback(name:String, fn:Array<Dynamic>->Dynamic):Void
		addFunction(name, fn);

	/** Registers every callback, split into readable groups below. */
	function registerCoreFunctions():Void
	{
		registerScriptFunctions();
		registerTweenFunctions();
		registerGameFunctions();
		registerGameFunctions2();
		registerSpriteFunctions();
		#if flxanimate
		registerAnimateFunctions();
		#end
		registerTextFunctions();
		registerSoundFunctions();
		registerReflectionFunctions();
		registerInputFunctions();
		registerFileFunctions();
		registerMenuFunctions();
		registerMiscFunctions();
		registerBackendFunctions();
		registerPianoKeyFunctions();
	}

	/** Creates global wrappers so scripts can call the API like normal functions. */
	function installWrappers():Void
	{
		if (engine == null) return;

		var parts:Array<String> = [];
		for (name in callbacks.keys())
			parts.push(wrapperFor(name));

		for (name in customFunctions.keys())
			parts.push(wrapperFor(name));

		// QuickJS is embedded without quickjs-libc, so `console` is provided here.
		parts.push('globalThis.console = {');
		parts.push('  log: (...a) => __psych_native("debugPrint", a.map(String).join(" ")),');
		parts.push('  info: (...a) => __psych_native("debugPrint", a.map(String).join(" ")),');
		parts.push('  warn: (...a) => __psych_native("debugPrint", "[warn] " + a.map(String).join(" ")),');
		parts.push('  error: (...a) => __psych_native("debugPrint", "[error] " + a.map(String).join(" "))');
		parts.push('};');

		var result = engine.eval(parts.join('\n'), '<api>');
		if (!result.ok) scriptError('Could not install the script API: ' + result.error);
	}

	static function wrapperFor(name:String):String
	{
		var quoted:String = haxe.Json.stringify(name);
		return 'globalThis.$name = (...args) => __psych_native($quoted, ...args);';
	}

	function handleNative(name:String, args:Array<Dynamic>):Dynamic
	{
		var fn:Array<Dynamic>->Dynamic = callbacks.get(name);
		if (fn == null) fn = customFunctions.get(name);
		if (fn == null) return null;

		nativeDepth++;
		try
		{
			var result:Dynamic = fn(args);
			nativeDepth--;
			return result;
		}
		catch (e:Dynamic)
		{
			nativeDepth--;
			scriptError('Native call "$name" failed: ' + Std.string(e));
			return null;
		}
	}

	// --- script variables ----------------------------------------------------

	/** Sets every global FunkinLua exposes, so ported scripts see the same data. */
	function setupVariables():Void
	{
		var game:PlayState = PlayState.instance;

		set('Function_StopLua', LuaUtils.Function_StopLua);
		set('Function_StopHScript', LuaUtils.Function_StopHScript);
		set('Function_StopAll', LuaUtils.Function_StopAll);
		set('Function_Stop', LuaUtils.Function_Stop);
		set('Function_Continue', LuaUtils.Function_Continue);
		set('jsDebugMode', false);
		set('jsDeprecatedWarnings', true);
		set('version', MainMenuState.psychEngineVersion.trim());
		set('modFolder', modFolder);
		set('scriptName', scriptName);
		set('scriptPath', scriptPath);
		set('scriptDirectory', scriptDirectory);
		set('modRoot', modRoot);
		set('currentModDirectory', Mods.currentModDirectory);
		set('buildTarget', LuaUtils.getBuildTarget());

		var song:SwagSong = PlayState.SONG;
		if (song != null)
		{
			set('curBpm', Conductor.bpm);
			set('bpm', song.bpm);
			set('scrollSpeed', song.speed);
			set('crochet', Conductor.crochet);
			set('stepCrochet', Conductor.stepCrochet);
			set('songLength', FlxG.sound.music != null ? FlxG.sound.music.length : 0);
			set('songName', song.song);
			set('songPath', Paths.formatToSongPath(song.song));
			set('loadedSongName', Song.loadedSongName);
			set('loadedSongPath', Paths.formatToSongPath(Song.loadedSongName));
			set('chartPath', Song.chartPath);
			set('startedCountdown', false);
			set('curStage', song.stage);

			set('isStoryMode', PlayState.isStoryMode);
			set('difficulty', PlayState.storyDifficulty);
			set('difficultyName', Difficulty.getString(PlayState.storyDifficulty, false));
			set('difficultyPath', Difficulty.getFilePath());
			set('difficultyNameTranslation', Difficulty.getString(PlayState.storyDifficulty, true));
			set('weekRaw', PlayState.storyWeek);
			set('week', WeekData.weeksList.length > PlayState.storyWeek ? WeekData.weeksList[PlayState.storyWeek] : '');
		}

		if (game != null)
		{
			@:privateAccess
			{
				var curSection:SwagSection = null;
				if (song != null && song.notes != null && game.curSection >= 0 && game.curSection < song.notes.length)
					curSection = song.notes[game.curSection];

				set('curSection', game.curSection);
				set('curBeat', game.curBeat);
				set('curStep', game.curStep);
				set('curDecBeat', game.curDecBeat);
				set('curDecStep', game.curDecStep);

				set('score', game.songScore);
				set('misses', game.songMisses);
				set('hits', game.songHits);
				set('combo', game.combo);
				set('deaths', PlayState.deathCounter);

				set('rating', game.ratingPercent);
				set('ratingName', game.ratingName);
				set('ratingFC', game.ratingFC);
				set('totalPlayed', game.totalPlayed);
				set('totalNotesHit', game.totalNotesHit);

				set('inGameOver', GameOverSubstate.instance != null);
				set('mustHitSection', curSection != null ? curSection.mustHitSection : false);
				set('altAnim', curSection != null ? curSection.altAnim : false);
				set('gfSection', curSection != null ? curSection.gfSection : false);

				set('healthGainMult', game.healthGain);
				set('healthLossMult', game.healthLoss);
				set('playbackRate', game.playbackRate);
				set('guitarHeroSustains', game.guitarHeroSustains);
				set('sustainHealth', game.sustainHealth);
				set('instakillOnMiss', game.instakillOnMiss);
				set('botPlay', game.cpuControlled);
				set('practice', game.practiceMode);

				// Custom lane counts (4 by default, see setNoteKeyCount())
				set('noteKeyCount', game.getNoteKeyCount());
				set('playerLaneCount', game.getNoteLaneCount(true));
				set('opponentLaneCount', game.getNoteLaneCount(false));

				set('boyfriendName', game.boyfriend != null ? game.boyfriend.curCharacter : song.player1);
				set('dadName', game.dad != null ? game.dad.curCharacter : song.player2);
				set('gfName', game.gf != null ? game.gf.curCharacter : song.gfVersion);

				set('defaultBoyfriendX', game.BF_X);
				set('defaultBoyfriendY', game.BF_Y);
				set('defaultOpponentX', game.DAD_X);
				set('defaultOpponentY', game.DAD_Y);
				set('defaultGirlfriendX', game.GF_X);
				set('defaultGirlfriendY', game.GF_Y);
			}
		}

		// Client preferences
		set('downscroll', ClientPrefs.data.downScroll);
		set('middlescroll', ClientPrefs.data.middleScroll);
		set('framerate', ClientPrefs.data.framerate);
		set('ghostTapping', ClientPrefs.data.ghostTapping);
		set('hideHud', ClientPrefs.data.hideHud);
		set('timeBarType', ClientPrefs.data.timeBarType);
		set('scoreZoom', ClientPrefs.data.scoreZoom);
		set('cameraZoomOnBeat', ClientPrefs.data.camZooms);
		set('flashingLights', ClientPrefs.data.flashing);
		set('noteOffset', ClientPrefs.data.noteOffset);
		set('healthBarAlpha', ClientPrefs.data.healthBarAlpha);
		set('noResetButton', ClientPrefs.data.noReset);
		set('lowQuality', ClientPrefs.data.lowQuality);
		set('shadersEnabled', ClientPrefs.data.shaders);

		set('noteSkin', ClientPrefs.data.noteSkin);
		set('noteSkinPostfix', Note.getNoteSkinPostfix());
		set('splashSkin', ClientPrefs.data.splashSkin);
		set('splashSkinPostfix', NoteSplash.getSplashSkinPostfix());
		set('splashAlpha', ClientPrefs.data.splashAlpha);
	}

	// --- argument helpers ----------------------------------------------------
	// JavaScript has no default parameters on our wrapper functions, everything
	// arrives as Dynamic, so every callback reads its arguments through these.

	inline static function arg(args:Array<Dynamic>, index:Int):Dynamic
		return (args != null && index >= 0 && index < args.length) ? args[index] : null;

	inline static function aStr(args:Array<Dynamic>, index:Int, def:String = ''):String
	{
		var value:Dynamic = arg(args, index);
		if (value == null) return def;
		return Std.string(value);
	}

	static function aNum(args:Array<Dynamic>, index:Int, def:Float = 0):Float
	{
		var value:Dynamic = arg(args, index);
		if (value == null) return def;
		if (Std.isOfType(value, Bool)) return (value == true) ? 1 : 0;

		var parsed:Null<Float> = Std.parseFloat(Std.string(value));
		return (parsed == null || Math.isNaN(parsed)) ? def : parsed;
	}

	inline static function aInt(args:Array<Dynamic>, index:Int, def:Int = 0):Int
		return Std.int(aNum(args, index, def));

	static function aBool(args:Array<Dynamic>, index:Int, def:Bool = false):Bool
	{
		var value:Dynamic = arg(args, index);
		if (value == null) return def;
		if (Std.isOfType(value, Bool)) return value == true;

		var text:String = Std.string(value).toLowerCase();
		return text == 'true' || text == '1';
	}

	static function aArr(args:Array<Dynamic>, index:Int):Array<Dynamic>
	{
		var value:Dynamic = arg(args, index);
		if (value == null) return [];
		if (Std.isOfType(value, Array)) return cast value;
		return [value];
	}

	// --- helpers -------------------------------------------------------------

	/** Finds the mod folder name a script belongs to (external folder included). */
	static function resolveModFolder(path:String):String
	{
		#if MODS_ALLOWED
		if(path == null) return null;

		for (root in Paths.getModsRoots())
		{
			if(!path.startsWith(root)) continue;

			var rest:String = path.substr(root.length);
			var slash:Int = rest.indexOf('/');
			if(slash > 0) return rest.substr(0, slash);
		}
		#end
		return null;
	}

	// --- script paths & relative paths ---------------------------------------
	// Scripts used to need absolute paths for every file operation because
	// `saveFile('x.json')` resolved through Paths.modFolders(), which points at
	// the app working directory on Android. Everything below resolves a relative
	// path against the script / mod that is currently running instead.

	static var RESERVED_FOLDER_NAMES:Array<String> = [
		'scripts', 'data', 'images', 'songs', 'sounds', 'music', 'characters',
		'stages', 'weeks', 'videos', 'shaders', 'fonts', 'custom_events',
		'custom_notetypes', 'custom_substates'
	];

	/** Everything up to (and including) the last slash of `path`. */
	static function folderOfPath(path:String):String
	{
		if (path == null) return '';

		var normalized:String = path.replace('\\', '/');
		var slash:Int = normalized.lastIndexOf('/');
		if (slash < 0) return '';
		return normalized.substr(0, slash + 1);
	}

	/** Parent of a folder path, `''` once the root is reached. */
	static function parentFolderOf(folder:String):String
	{
		if (folder == null || folder.length < 2) return '';

		var trimmed:String = folder.substr(0, folder.length - 1);
		var slash:Int = trimmed.lastIndexOf('/');
		if (slash < 0) return '';
		return trimmed.substr(0, slash + 1);
	}

	/** `/sdcard/x`, `C:/x` and `\\server\x` are already rooted. */
	static function isAbsoluteFilePath(path:String):Bool
	{
		if (path == null || path.length < 1) return false;
		if (path.charAt(0) == '/' || path.charAt(0) == '\\') return true;
		return path.length > 1 && path.charAt(1) == ':';
	}

	/** Collapses `//`, `./` and `../` so the result can be opened directly. */
	static function collapseFilePath(path:String):String
	{
		if (path == null) return null;

		var normalized:String = path.replace('\\', '/');
		var absolute:Bool = normalized.charAt(0) == '/';
		var result:Array<String> = [];

		for (part in normalized.split('/'))
		{
			if (part == null || part.length < 1 || part == '.') continue;

			if (part == '..')
			{
				if (result.length > 0 && result[result.length - 1] != '..') result.pop();
				else if (!absolute) result.push('..');
				continue;
			}
			result.push(part);
		}

		var joined:String = result.join('/');
		if (absolute) joined = '/' + joined;
		if (normalized.endsWith('/') && !joined.endsWith('/')) joined += '/';
		return joined;
	}

	/** Real file/folder **or** something packed inside the APK. */
	static function pathExists(path:String):Bool
	{
		if (path == null || path.length < 1) return false;

		#if sys
		try { if (FileSystem.exists(path)) return true; } catch (e:Dynamic) {}
		#end

		try { if (Assets.exists(path)) return true; } catch (e:Dynamic) {}
		return false;
	}

	/** Creates `folder` and every missing parent folder. */
	static function createFoldersFor(folder:String):Void
	{
		#if sys
		if (folder == null || folder.length < 1) return;

		var exists:Bool = false;
		try
		{
			exists = FileSystem.exists(folder);
		}
		catch (e:Dynamic) {}

		if (exists) return;

		var parent:String = parentFolderOf(folder);
		if (parent.length > 0 && parent != folder) createFoldersFor(parent);

		try
		{
			FileSystem.createDirectory(folder);
		}
		catch (e:Dynamic) {}
		#end
	}

	/** `<root><modName>/` of an existing mod folder, `mods/<modName>/` otherwise. */
	static function modsRootFor(modName:String):String
	{
		#if MODS_ALLOWED
		for (root in Paths.getModsRoots())
		{
			var base:String = root.endsWith('/') ? root : root + '/';
			var folder:String = base + modName + '/';
			if (pathExists(folder)) return folder;
		}
		#end
		return 'mods/' + modName + '/';
	}

	/** Folder that receives writes when the script does not live inside a mod. */
	static function defaultWriteFolder():String
	{
		#if MODS_ALLOWED
		for (root in Paths.getModsRoots())
		{
			var base:String = root.endsWith('/') ? root : root + '/';
			if (pathExists(base)) return base;
		}
		#end
		return 'mods/';
	}

	/** Fills `scriptPath`, `scriptDirectory` and `modRoot` from the script name. */
	function setupScriptPaths():Void
	{
		scriptPath = scriptName == null ? '' : scriptName.replace('\\', '/');
		scriptDirectory = folderOfPath(scriptPath);

		#if MODS_ALLOWED
		for (root in Paths.getModsRoots())
		{
			var base:String = root.endsWith('/') ? root : root + '/';
			if (!scriptDirectory.startsWith(base)) continue;

			var rest:String = scriptDirectory.substr(base.length); // "MyMod/scripts/"
			var slash:Int = rest.indexOf('/');
			var first:String = slash > 0 ? rest.substr(0, slash) : '';

			// A script inside `<mods>/scripts/` does not belong to a mod folder
			if (first.length > 0 && !RESERVED_FOLDER_NAMES.contains(first.toLowerCase()))
				modRoot = base + first + '/';
			else
				modRoot = base;
			break;
		}
		#end

		if (modRoot.length < 1)
		{
			var modName:String = (modFolder != null && modFolder.length > 0) ? modFolder : Mods.currentModDirectory;
			if (modName != null && modName.length > 0) modRoot = modsRootFor(modName);
			else modRoot = scriptDirectory;
		}

		// Scripts shipped inside the APK cannot write next to themselves
		if (modRoot.startsWith('assets/')) modRoot = defaultWriteFolder();
	}

	/**
	 * Turns a path written by a script into a real filesystem path.
	 *
	 * * `/storage/0/x.json`, `C:/x.json` -> used as-is
	 * * `./saves/x.json`, `../x.json`    -> relative to the script's own folder
	 * * `saves/x.json`                   -> relative to the mod root
	 */
	public function resolvePath(path:String):String
	{
		if (path == null || path.length < 1) return path;

		var normalized:String = path.replace('\\', '/');
		if (isAbsoluteFilePath(normalized)) return normalized;
		if (normalized.startsWith('mods/') || normalized.startsWith('assets/')) return collapseFilePath(normalized);

		var base:String = (modRoot.length > 0) ? modRoot : defaultWriteFolder();

		if (normalized == '.' || normalized == '..' || normalized.startsWith('./') || normalized.startsWith('../'))
		{
			var folder:String = scriptDirectory.length > 0 ? scriptDirectory : base;
			var rest:String = normalized;

			while (rest.startsWith('../'))
			{
				folder = parentFolderOf(folder);
				rest = rest.substr(3);
			}
			if (rest.startsWith('./')) rest = rest.substr(2);
			if (rest.length < 1) return folder;

			return collapseFilePath(folder + rest);
		}

		return collapseFilePath(base + normalized);
	}

	/**
	 * Same rules as `resolvePath()` but for reading: the script folder and
	 * `assets/` are tried as well, so packed files are still found.
	 */
	public function resolveReadPath(path:String):String
	{
		if (path == null || path.length < 1) return path;

		var normalized:String = path.replace('\\', '/');
		if (isAbsoluteFilePath(normalized)) return normalized;

		var candidates:Array<String> = [resolvePath(normalized)];
		if (scriptDirectory.length > 0) candidates.push(collapseFilePath(scriptDirectory + normalized));
		if (modRoot.length > 0) candidates.push(collapseFilePath(modRoot + normalized));
		// Packed assets are addressed as `assets/shared/...`, Paths knows the layout
		if (!normalized.startsWith('assets/') && !normalized.startsWith('mods/')) candidates.push(Paths.getPath(normalized, TEXT));

		for (candidate in candidates)
			if (candidate != null && candidate.length > 0 && pathExists(candidate)) return candidate;

		return candidates[0];
	}

	static function resolveObject(name:String):Dynamic
	{
		if (name == null || name.length == 0) return null;
		return LuaUtils.getObjectDirectly(name);
	}

	/** Object that receives new sprites (PlayState, GameOver or custom substate). */
	static function targetInstance():Dynamic
	{
		if (CustomSubstate.instance != null) return CustomSubstate.instance;
		return LuaUtils.getTargetInstance();
	}

	static function findScript(scriptFile:String, ext:String = '.js'):String
	{
		if (scriptFile == null || scriptFile.length < 1) return null;
		if (!scriptFile.endsWith(ext)) scriptFile += ext;

		var path:String = Paths.getPath(scriptFile, TEXT);
		if (FileSystem.exists(path)) return path;
		if (FileSystem.exists(scriptFile)) return scriptFile;
		return null;
	}

	inline static function scriptColor(color:String):FlxColor
		return CoolUtil.colorFromString(color);

	// --- scripts -------------------------------------------------------------

	static function findRunningScript(scriptFile:String):FunkinJS
	{
		var game:PlayState = PlayState.instance;
		if (game == null || scriptFile == null || scriptFile.length < 1) return null;

		var target:String = scriptFile.replace('\\', '/');
		for (script in game.jsArray)
		{
			if (script == null || script.closed) continue;

			var name:String = script.scriptName.replace('\\', '/');
			if (name == target || name.endsWith('/' + target) || name.endsWith(target)) return script;
		}
		return null;
	}

	function registerScriptFunctions():Void
	{
		addFunction(backend.SecStr.h('3d3f2e082f343433343d093928332a2e29'), function(args:Array<Dynamic>):Dynamic {
			var running:Array<String> = [];
			var game:PlayState = PlayState.instance;
			if (game != null)
			{
				for (script in game.jsArray)
					if (script != null && !script.closed) running.push(script.scriptName);
			}
			return running;
		});

		addFunction(backend.SecStr.h('393b3636093928332a2e'), function(args:Array<Dynamic>):Dynamic {
			var scriptFile:String = aStr(args, 0);
			var funcName:String = aStr(args, 1);
			if (funcName.length < 1) return null;

			var script:FunkinJS = findRunningScript(scriptFile);
			if (script != null) return script.call(funcName, aArr(args, 2));
			return null;
		});

		addFunction(backend.SecStr.h('3329082f343433343d'), function(args:Array<Dynamic>):Dynamic
			return findRunningScript(aStr(args, 0)) != null);

		// Shared on purpose: `setVar`/`getVar` pass values between scripts, so
		// they stay in the state-wide map (tags use the per-script namespace).
		addFunction(backend.SecStr.h('293f2e0c3b28'), function(args:Array<Dynamic>):Dynamic {
			var varName:String = aStr(args, 0);
			var value:Dynamic = arg(args, 1);
			MusicBeatState.getVariables().set(varName, value);
			return value;
		});

		addFunction(backend.SecStr.h('3d3f2e0c3b28'), function(args:Array<Dynamic>):Dynamic
			return MusicBeatState.getVariables().get(aStr(args, 0)));

		// JavaScript flavoured aliases, the Lua/HScript ones are not usable here
		addLocalCallback('addJSScript', function(args:Array<Dynamic>):Dynamic {
			var scriptFile:String = aStr(args, 0);
			var path:String = findScript(scriptFile, '.js');
			if (path == null)
			{
				jsTrace('addJSScript: Script "$scriptFile" does not exist!');
				return false;
			}

			if (!aBool(args, 1) && findRunningScript(path) != null)
			{
				jsTrace('addJSScript: The script "$path" is already running!');
				return false;
			}

			var game:PlayState = PlayState.instance;
			if (game == null) return false;
			return game.startJSNamed(path);
		});
		addLocalCallback('addScript', callbacks.get('addJSScript'));

		addLocalCallback('removeJSScript', function(args:Array<Dynamic>):Dynamic {
			var requested:String = aStr(args, 0);
			var game:PlayState = PlayState.instance;
			if (game == null || requested.length < 1) return false;

			var path:String = findScript(requested, '.js');
			var target:String = (path != null ? path : requested).replace('\\', '/');

			var toRemove:Array<FunkinJS> = [];
			for (script in game.jsArray)
			{
				if (script == null) continue;

				var name:String = script.scriptName.replace('\\', '/');
				if (name == target || name.endsWith('/' + target) || name.endsWith(target)) toRemove.push(script);
			}

			for (script in toRemove)
			{
				script.close();
				game.jsArray.remove(script);
			}
			return toRemove.length > 0;
		});
		addLocalCallback('removeScript', callbacks.get('removeJSScript'));

		// Names used by Lua mods: on this platform every script is JavaScript, so
		// they load/remove .js files instead of silently doing nothing.
		addLocalCallback('addLuaScript', callbacks.get('addJSScript'));
		addLocalCallback('addHScript', callbacks.get('addJSScript'));
		addLocalCallback('removeLuaScript', callbacks.get('removeJSScript'));
		addLocalCallback('removeHScript', callbacks.get('removeJSScript'));

		addLocalCallback('setOnScripts', function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;

			var exclusions:Array<String> = cast aArr(args, 3);
			if (aBool(args, 2) && !exclusions.contains(scriptName)) exclusions.push(scriptName);

			game.setOnJS(aStr(args, 0), arg(args, 1), exclusions);
			return null;
		});

		addLocalCallback('callOnScripts', function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;

			var exclusions:Array<String> = cast aArr(args, 4);
			if (aBool(args, 3, true) && !exclusions.contains(scriptName)) exclusions.push(scriptName);

			var excludeValues:Dynamic = arg(args, 5);
			return game.callOnJS(aStr(args, 0), aArr(args, 1), aBool(args, 2),
				exclusions, Std.isOfType(excludeValues, Array) ? cast excludeValues : null);
		});

		addFunction(backend.SecStr.h('36353b3e0935343d'), function(args:Array<Dynamic>):Dynamic {
			var name:String = aStr(args, 0);
			if (name.length < 1) name = Song.loadedSongName;

			var difficultyNum:Int = aInt(args, 1, -1);
			if (difficultyNum == -1) difficultyNum = PlayState.storyDifficulty;

			var poop:String = Highscore.formatSong(name, difficultyNum);
			Song.loadFromJson(poop, name);
			PlayState.storyDifficulty = difficultyNum;
			FlxG.state.persistentUpdate = false;
			LoadingState.loadAndSwitchState(new PlayState());

			if (FlxG.sound.music != null)
			{
				FlxG.sound.music.pause();
				FlxG.sound.music.volume = 0;
			}

			var game:PlayState = PlayState.instance;
			if (game != null && game.vocals != null)
			{
				game.vocals.pause();
				game.vocals.volume = 0;
			}
			FlxG.camera.followLerp = 0;
			return true;
		});
	}

	// --- tweens & timers -----------------------------------------------------

	function callTweenHook(funcName:String, tweenTag:String, vars:String):Void
	{
		var game:PlayState = PlayState.instance;
		if (game == null || funcName == null || funcName.length < 1) return;
		game.callOnScripts(funcName, [tweenTag, vars]);
	}

	function oldTweenFunction(tag:String, vars:String, tweenValue:Dynamic, duration:Float, ease:String, funcName:String):Dynamic
	{
		var target:Dynamic = LuaUtils.tweenPrepare(tag, vars);
		if (target == null)
		{
			jsTrace('$funcName: Couldnt find object: $vars');
			return null;
		}

		if (tag == null || tag.length < 1)
		{
			FlxTween.tween(target, tweenValue, duration, {ease: LuaUtils.getTweenEaseByString(ease)});
			return null;
		}

		var originalTag:String = tag;
		tag = 'tween_' + LuaUtils.formatVariable(tag);
		LuaUtils.cancelTween(tag);

		var variables = LuaUtils.vars();
		variables.set(tag, FlxTween.tween(target, tweenValue, duration, {ease: LuaUtils.getTweenEaseByString(ease),
			onComplete: function(twn:FlxTween)
			{
				variables.remove(tag);
				callTweenHook('onTweenCompleted', originalTag, vars);
			}
		}));
		return originalTag;
	}

	function noteTweenFunction(tag:String, note:Int, data:Dynamic, duration:Float, ease:String):Dynamic
	{
		var game:PlayState = PlayState.instance;
		if (game == null || game.strumLineNotes == null || game.strumLineNotes.length < 1) return null;

		var strumNote:StrumNote = game.strumLineNotes.members[note % game.strumLineNotes.length];
		if (strumNote == null) return null;

		if (tag == null || tag.length < 1)
		{
			FlxTween.tween(strumNote, data, duration, {ease: LuaUtils.getTweenEaseByString(ease)});
			return null;
		}

		var originalTag:String = tag;
		tag = 'tween_' + LuaUtils.formatVariable(tag);
		LuaUtils.cancelTween(tag);

		var variables = LuaUtils.vars();
		variables.set(tag, FlxTween.tween(strumNote, data, duration, {ease: LuaUtils.getTweenEaseByString(ease),
			onComplete: function(twn:FlxTween)
			{
				variables.remove(tag);
				callTweenHook('onTweenCompleted', originalTag, '');
			}
		}));
		return originalTag;
	}

	function registerTweenFunctions():Void
	{
		addFunction(backend.SecStr.h('292e3b282e0e2d3f3f34'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			var vars:String = aStr(args, 1);
			var values:Dynamic = arg(args, 2);
			var duration:Float = aNum(args, 3, 1);
			var options:Dynamic = arg(args, 4);

			if (values == null)
			{
				jsTrace('startTween: No values on 2nd argument!');
				return null;
			}

			var target:Dynamic = LuaUtils.tweenPrepare(tag, vars);
			if (target == null)
			{
				jsTrace('startTween: Couldnt find object: $vars');
				return null;
			}

			var parsed:Dynamic = LuaUtils.getLuaTween(options);
			var variables = LuaUtils.vars();
			var originalTag:String = tag;
			var storedTag:String = (tag != null && tag.length > 0) ? 'tween_' + LuaUtils.formatVariable(tag) : null;
			var tweenOptions:Dynamic = null;

			if (parsed != null)
			{
				tweenOptions = {
					type: parsed.type,
					ease: parsed.ease,
					startDelay: parsed.startDelay,
					loopDelay: parsed.loopDelay,
					onStart: function(twn:FlxTween)
					{
						if (parsed.onStart != null) callTweenHook(parsed.onStart, originalTag, vars);
					},
					onUpdate: function(twn:FlxTween)
					{
						if (parsed.onUpdate != null) callTweenHook(parsed.onUpdate, originalTag, vars);
					},
					onComplete: function(twn:FlxTween)
					{
						if (twn.type == FlxTweenType.ONESHOT || twn.type == FlxTweenType.BACKWARD)
						{
							if (storedTag != null) variables.remove(storedTag);
						}
						if (parsed.onComplete != null) callTweenHook(parsed.onComplete, originalTag, vars);
					}
				};
			}

			var tween:FlxTween = FlxTween.tween(target, values, duration, tweenOptions);
			if (storedTag != null)
			{
				LuaUtils.cancelTween(storedTag);
				variables.set(storedTag, tween);
				return originalTag;
			}
			return null;
		});

		addFunction(backend.SecStr.h('3e350e2d3f3f3402'), function(args:Array<Dynamic>):Dynamic
			return oldTweenFunction(aStr(args, 0), aStr(args, 1), {x: aNum(args, 2)}, aNum(args, 3, 1), aStr(args, 4, 'linear'), 'doTweenX'));
		addFunction(backend.SecStr.h('3e350e2d3f3f3403'), function(args:Array<Dynamic>):Dynamic
			return oldTweenFunction(aStr(args, 0), aStr(args, 1), {y: aNum(args, 2)}, aNum(args, 3, 1), aStr(args, 4, 'linear'), 'doTweenY'));
		addFunction(backend.SecStr.h('3e350e2d3f3f341b343d363f'), function(args:Array<Dynamic>):Dynamic
			return oldTweenFunction(aStr(args, 0), aStr(args, 1), {angle: aNum(args, 2)}, aNum(args, 3, 1), aStr(args, 4, 'linear'), 'doTweenAngle'));
		addFunction(backend.SecStr.h('3e350e2d3f3f341b362a323b'), function(args:Array<Dynamic>):Dynamic
			return oldTweenFunction(aStr(args, 0), aStr(args, 1), {alpha: aNum(args, 2)}, aNum(args, 3, 1), aStr(args, 4, 'linear'), 'doTweenAlpha'));

		addFunction(backend.SecStr.h('3e350e2d3f3f3400353537'), function(args:Array<Dynamic>):Dynamic {
			var camera:String = aStr(args, 1, 'camGame');
			switch(camera.toLowerCase())
			{
				case 'camgame' | 'game': camera = 'camGame';
				case 'camhud' | 'hud': camera = 'camHUD';
				case 'camother' | 'other': camera = 'camOther';
				default:
					var cam:Dynamic = LuaUtils.vars().get(camera);
					if (cam == null || !Std.isOfType(cam, FlxCamera)) camera = 'camGame';
			}
			return oldTweenFunction(aStr(args, 0), camera, {zoom: aNum(args, 2)}, aNum(args, 3, 1), aStr(args, 4, 'linear'), 'doTweenZoom');
		});

		addFunction(backend.SecStr.h('3e350e2d3f3f341935363528'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			var vars:String = aStr(args, 1);
			var targetColor:String = aStr(args, 2, 'FFFFFF');
			var duration:Float = aNum(args, 3, 1);
			var ease:String = aStr(args, 4, 'linear');

			var target:Dynamic = LuaUtils.tweenPrepare(tag, vars);
			if (target == null)
			{
				jsTrace('doTweenColor: Couldnt find object: $vars');
				return null;
			}

			var curColor:FlxColor = target.color;
			curColor.alphaFloat = target.alpha;

			if (tag != null && tag.length > 0)
			{
				var originalTag:String = tag;
				tag = 'tween_' + LuaUtils.formatVariable(tag);
				LuaUtils.cancelTween(tag);

				var variables = LuaUtils.vars();
				variables.set(tag, FlxTween.color(target, duration, curColor, CoolUtil.colorFromString(targetColor), {
					ease: LuaUtils.getTweenEaseByString(ease),
					onComplete: function(twn:FlxTween)
					{
						variables.remove(tag);
						callTweenHook('onTweenCompleted', originalTag, vars);
					}
				}));
				return originalTag;
			}

			FlxTween.color(target, duration, curColor, CoolUtil.colorFromString(targetColor), {ease: LuaUtils.getTweenEaseByString(ease)});
			return null;
		});

		addFunction(backend.SecStr.h('34352e3f0e2d3f3f3402'), function(args:Array<Dynamic>):Dynamic
			return noteTweenFunction(aStr(args, 0), aInt(args, 1), {x: aNum(args, 2)}, aNum(args, 3, 1), aStr(args, 4, 'linear')));
		addFunction(backend.SecStr.h('34352e3f0e2d3f3f3403'), function(args:Array<Dynamic>):Dynamic
			return noteTweenFunction(aStr(args, 0), aInt(args, 1), {y: aNum(args, 2)}, aNum(args, 3, 1), aStr(args, 4, 'linear')));
		addFunction(backend.SecStr.h('34352e3f0e2d3f3f341b343d363f'), function(args:Array<Dynamic>):Dynamic
			return noteTweenFunction(aStr(args, 0), aInt(args, 1), {angle: aNum(args, 2)}, aNum(args, 3, 1), aStr(args, 4, 'linear')));
		addFunction(backend.SecStr.h('34352e3f0e2d3f3f341b362a323b'), function(args:Array<Dynamic>):Dynamic
			return noteTweenFunction(aStr(args, 0), aInt(args, 1), {alpha: aNum(args, 2)}, aNum(args, 3, 1), aStr(args, 4, 'linear')));
		addFunction(backend.SecStr.h('34352e3f0e2d3f3f341e33283f392e333534'), function(args:Array<Dynamic>):Dynamic
			return noteTweenFunction(aStr(args, 0), aInt(args, 1), {direction: aNum(args, 2)}, aNum(args, 3, 1), aStr(args, 4, 'linear')));

		addFunction(backend.SecStr.h('393b34393f360e2d3f3f34'), function(args:Array<Dynamic>):Dynamic {
			LuaUtils.cancelTween(aStr(args, 0));
			return null;
		});

		addFunction(backend.SecStr.h('282f340e33373f28'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			var time:Float = aNum(args, 1, 1);
			var loops:Int = aInt(args, 2, 1);

			LuaUtils.cancelTimer(tag);

			var variables = LuaUtils.vars();
			var originalTag:String = tag;
			tag = LuaUtils.formatVariable('timer_$tag');

			variables.set(tag, new FlxTimer().start(time, function(tmr:FlxTimer)
			{
				if (tmr.finished) variables.remove(tag);

				var game:PlayState = PlayState.instance;
				if (game != null) game.callOnScripts('onTimerCompleted', [originalTag, tmr.loops, tmr.loopsLeft]);
			}, loops));
			return tag;
		});

		addFunction(backend.SecStr.h('393b34393f360e33373f28'), function(args:Array<Dynamic>):Dynamic {
			LuaUtils.cancelTimer(aStr(args, 0));
			return null;
		});
	}


	// --- score, song & camera ------------------------------------------------

	function registerGameFunctions():Void
	{
		addFunction(backend.SecStr.h('3b3e3e093935283f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.songScore += aInt(args, 0);
			game.RecalculateRating();
			return null;
		});
		addFunction(backend.SecStr.h('3b3e3e173329293f29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.songMisses += aInt(args, 0);
			game.RecalculateRating();
			return null;
		});
		addFunction(backend.SecStr.h('3b3e3e12332e29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.songHits += aInt(args, 0);
			game.RecalculateRating();
			return null;
		});
		addFunction(backend.SecStr.h('293f2e093935283f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.songScore = aInt(args, 0);
			game.RecalculateRating();
			return null;
		});
		addFunction(backend.SecStr.h('293f2e173329293f29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.songMisses = aInt(args, 0);
			game.RecalculateRating();
			return null;
		});
		addFunction(backend.SecStr.h('293f2e12332e29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.songHits = aInt(args, 0);
			game.RecalculateRating();
			return null;
		});

		// ------------------------------------------------------------------
		// Note lanes: 2K / 3K / 5K / 6K ... (default 4 columns per side)
		// `player` is true for the player strum line (that is the default) and
		// false for the opponent one. `key` is the chart column, 0 = leftmost.
		// Changing the count rebuilds the receptors and drops the notes of the
		// columns that no longer exist, so call these before startCountdown()
		// unless you really want to shrink the chart while playing.
		// ------------------------------------------------------------------
		addFunction(backend.SecStr.h('3d3f2e14352e3f113f2319352f342e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			return game.getNoteKeyCount();
		});
		addFunction(backend.SecStr.h('293f2e14352e3f113f2319352f342e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			return game.setNoteKeyCount(aInt(args, 0, 4));
		});
		addFunction(backend.SecStr.h('293f2e14352e3f163b343f19352f342e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			return game.setNoteLaneCount(aBool(args, 0, true), aInt(args, 1, 4));
		});
		addFunction(backend.SecStr.h('3d3f2e14352e3f163b343f19352f342e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			return game.getNoteLaneCount(aBool(args, 0, true));
		});
		addFunction(backend.SecStr.h('332914352e3f163b343f1f343b38363f3e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return false;
			return game.isNoteLaneEnabled(aInt(args, 1, 0), aBool(args, 0, true));
		});
		addFunction(backend.SecStr.h('293f2e14352e3f163b343f1f343b38363f3e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return false;
			return game.setNoteLaneEnabled(aBool(args, 0, true), aInt(args, 1, 0), aBool(args, 2, true));
		});
		addFunction(backend.SecStr.h('3b3e3e14352e3f163b343f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return -1;
			return game.addNoteLane(aBool(args, 0, true));
		});
		addFunction(backend.SecStr.h('283f37352c3f14352e3f163b343f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return false;
			return game.removeNoteLane(aBool(args, 0, true), aInt(args, 1, -1));
		});
		addFunction(backend.SecStr.h('293f2e14352e3f163b343f153c3c293f2e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return false;
			return game.setNoteLaneOffset(aBool(args, 0, true), aInt(args, 1, 0), aNum(args, 2), aNum(args, 3));
		});
		addFunction(backend.SecStr.h('293f2e14352e3f163b343f1b362a323b'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return false;
			return game.setNoteLaneAlpha(aBool(args, 0, true), aInt(args, 1, 0), aNum(args, 2, 1));
		});
		addFunction(backend.SecStr.h('283f293f2e14352e3f163b343f29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.resetNoteLanes();
			return null;
		});

		addFunction(backend.SecStr.h('293f2e123f3b362e32'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			// `health` is a raw float that may exceed healthMax: the HUD then shows
			// more than 100% (e.g. 2.4 / 2 = 120%) instead of raising the max.
			game.health = aNum(args, 0, 1);
			return game.health;
		});
		addFunction(backend.SecStr.h('3b3e3e123f3b362e32'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.health = game.health + aNum(args, 0);
			return game.health;
		});
		addFunction(backend.SecStr.h('3d3f2e123f3b362e32'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.health : 0;
		});
		addFunction(backend.SecStr.h('293f2e123f3b362e32152c3f283c36352d'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthOverflow = aBool(args, 0, true);
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e123f3b362e32152c3f283c36352d'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.healthOverflow : true);

		//Health customization (same names as the Lua API)
		addFunction(backend.SecStr.h('3d3f2e123f3b362e32173b22'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.healthMax : 2);
		addFunction(backend.SecStr.h('293f2e123f3b362e32173b22'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.setHealthMax(aNum(args, 0, 2));
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e123f3b362e32173334'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.healthMin : 0);
		addFunction(backend.SecStr.h('293f2e123f3b362e32173334'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.setHealthMin(aNum(args, 0));
			return null;
		});
		addFunction(backend.SecStr.h('293f2e123f3b362e3218352f343e29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.setHealthBounds(aNum(args, 0), aNum(args, 1, 2));
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e123f3b362e321e33292a363b23173b22'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.getHealthDisplayMax() : 2);
		addFunction(backend.SecStr.h('293f2e123f3b362e321e33292a363b23173b22'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.setHealthDisplayMax(aNum(args, 0));
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e123f3b362e320a3f28393f342e'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.getHealthPercent() : 0);
		addFunction(backend.SecStr.h('293f2e123f3b362e320a3f28393f342e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.setHealthPercent(aNum(args, 0, 50));
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e1e3f3b2e32123f3b362e32'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.deathHealth : 0);
		addFunction(backend.SecStr.h('293f2e1e3f3b2e32123f3b362e32'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.deathHealth = aNum(args, 0);
			return null;
		});
		addFunction(backend.SecStr.h('293f2e123f3b362e3219363b372a'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthClamp = aBool(args, 0, true);
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e123f3b362e3219363b372a'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.healthClamp : true);
		addFunction(backend.SecStr.h('293f2e123f3b362e3216353931'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthLocked = aBool(args, 0);
			return null;
		});
		addFunction(backend.SecStr.h('3329123f3b362e32163539313f3e'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.healthLocked : false);
		addFunction(backend.SecStr.h('293f2e13342c3334393338363f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthLocked = aBool(args, 0, true);
			return null;
		});
		addFunction(backend.SecStr.h('332913342c3334393338363f'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.healthLocked : false);
		addFunction(backend.SecStr.h('293f2e123f3b362e32083f3d3f34'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthRegen = aNum(args, 0);
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e123f3b362e32083f3d3f34'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.healthRegen : 0);
		addFunction(backend.SecStr.h('293f2e123f3b362e321e283b3334'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthDrain = aNum(args, 0);
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e123f3b362e321e283b3334'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.healthDrain : 0);
		addFunction(backend.SecStr.h('293f2e123f3b362e321d3b3334'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthGain = aNum(args, 0, 1);
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e123f3b362e321d3b3334'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.healthGain : 1);
		addFunction(backend.SecStr.h('293f2e123f3b362e3216352929'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthLoss = aNum(args, 0, 1);
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e123f3b362e3216352929'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.healthLoss : 1);
		addFunction(backend.SecStr.h('293f2e092f292e3b3334123f3b362e32'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.sustainHealth = aBool(args, 0, false);
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e092f292e3b3334123f3b362e32'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.sustainHealth : false);
		addFunction(backend.SecStr.h('293f2e092f292e3b3334123f3b362e32172f362e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.sustainHealthMult = aNum(args, 0, 1);
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e092f292e3b3334123f3b362e32172f362e'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.sustainHealthMult : 1);

		// FPS / memory panel (see psychlua/OverlayFunctions.hx)
		addFunction(backend.SecStr.h('3d3f2e1c0a09'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? FlxG.drawFramerate : panel.currentFPS;
		});
		addFunction(backend.SecStr.h('3d3f2e0a2835393f2929173f37352823'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? 0.0 : panel.processMemoryMB;
		});
		addFunction(backend.SecStr.h('3d3f2e1e3b2e3b173f37352823'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? 0.0 : panel.dataMemoryMB;
		});
		addFunction(backend.SecStr.h('3d3f2e1e3f2c33393f173f37352823'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? 0.0 : panel.deviceMemoryMB;
		});
		addFunction(backend.SecStr.h('3d3f2e173f373528230a3f28393f342e'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? 0.0 : panel.memoryPercent;
		});
		addFunction(backend.SecStr.h('3d3f2e190a0f0f293b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? -1.0 : panel.cpuUsagePercent;
		});
		addFunction(backend.SecStr.h('3d3f2e190a0f1c283f2b2f3f343923'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? -1.0 : panel.cpuCurrentMHz;
		});
		addFunction(backend.SecStr.h('3d3f2e190a0f173b221c283f2b2f3f343923'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? -1.0 : panel.cpuMaxMHz;
		});
		addFunction(backend.SecStr.h('3d3f2e190a0f1935283f29'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? -1 : panel.cpuCores;
		});
		addFunction(backend.SecStr.h('293f2e1c0a090a3b343f360c33293338363f'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			if (panel != null) panel.visible = aBool(args, 0, true);
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e1c0a090a3b343f360c33293338363f'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? false : panel.visible;
		});
		addFunction(backend.SecStr.h('293f2e1c0a090a3b343f361b362a323b'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			if (panel != null) panel.alpha = Math.max(0, Math.min(1, aNum(args, 0, 1)));
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e1c0a090a3b343f361b362a323b'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? 0.0 : panel.alpha;
		});
		addFunction(backend.SecStr.h('293f2e1c0a090a3b343f360a3529332e333534'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			if (panel == null) return null;

			panel.x = aNum(args, 0, FPSCounter.DEFAULT_X);
			panel.y = aNum(args, 1, FPSCounter.DEFAULT_Y);
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e1c0a090a3b343f3602'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? 0.0 : panel.x;
		});
		addFunction(backend.SecStr.h('3d3f2e1c0a090a3b343f3603'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? 0.0 : panel.y;
		});
		addFunction(backend.SecStr.h('293f2e1c0a090a3b343f36193536363b2a293f3e'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			if (panel != null) panel.setCollapsed(aBool(args, 0, true));
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e1c0a090a3b343f36193536363b2a293f3e'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? false : panel.collapsed;
		});
		addFunction(backend.SecStr.h('2e353d3d363f1c0a090a3b343f36'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			if (panel != null) panel.toggleCollapsed();
			return null;
		});
		addFunction(backend.SecStr.h('293f2e1c0a090a3b343f3619363339313b38363f'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			if (panel != null) panel.clickable = aBool(args, 0, true);
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e1c0a090a3b343f3619363339313b38363f'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? false : panel.clickable;
		});
		addFunction(backend.SecStr.h('293f2e1c0a090a3b343f360e3f222e1935363528'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			if (panel != null) panel.setTextColor(backend.FpsPanelApi.parseColor(args[0], -1));
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e1c0a090a3b343f360e3f222e1935363528'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? -1 : panel.textColorOverride;
		});
		addFunction(backend.SecStr.h('293f2e1c0a090a3b343f361c35342e0933203f'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			if (panel != null) panel.setFontSize(Std.int(aNum(args, 0, FPSCounter.DEFAULT_FONT_SIZE)));
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e1c0a090a3b343f361c35342e0933203f'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? FPSCounter.DEFAULT_FONT_SIZE : panel.fontSize;
		});
		addFunction(backend.SecStr.h('293f2e1c0a090a3b343f36183b39313d28352f343e0c33293338363f'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			if (panel != null) panel.setBackgroundVisible(aBool(args, 0, true));
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e1c0a090a3b343f36183b39313d28352f343e0c33293338363f'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? false : panel.backgroundVisible;
		});
		addFunction(backend.SecStr.h('293f2e1c0a090a3b343f36183b39313d28352f343e1935363528'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			if (panel == null) return null;

			var raw:Dynamic = args.length > 0 ? args[0] : null;
			if (raw == null || (Std.isOfType(raw, String) && StringTools.trim(cast raw).length < 1))
			{
				panel.setBackgroundVisible(false);
				return null;
			}
			panel.setBackgroundColor(backend.FpsPanelApi.parseColor(raw, FPSCounter.DEFAULT_BACKGROUND_COLOR), true);
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e1c0a090a3b343f36183b39313d28352f343e1935363528'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? 0 : panel.backgroundColor;
		});
		addFunction(backend.SecStr.h('293f2e1c0a090a3b343f36183b39313d28352f343e1b362a323b'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			if (panel == null) return null;

			var alpha:Int = Math.round(Math.max(0, Math.min(1, aNum(args, 0, 0.6))) * 255);
			panel.setBackgroundColor((panel.backgroundColor & 0x00FFFFFF) | (alpha << 24), true);
			return null;
		});
		addFunction(backend.SecStr.h('293f2e1c0a090a3b343f36183b39313d28352f343e13373b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var path:String = aStr(args, 0, '');
			if (!backend.FpsPanelApi.setBackgroundImage(path))
				jsTrace('setFPSPanelBackgroundImage: image "' + path + '" not found');
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e1c0a090a3b343f36183b39313d28352f343e13373b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null || panel.backgroundImage == null ? '' : panel.backgroundName;
		});
		addFunction(backend.SecStr.h('293f2e1c0a090a3b343f36183b39313d28352f343e13373b3d3f1b362a323b'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			if (panel == null) return null;

			panel.backgroundImageAlpha = Math.max(0, Math.min(1, aNum(args, 0, 1)));
			panel.layoutBackground();
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e1c0a090a3b343f36183b39313d28352f343e13373b3d3f1b362a323b'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			return panel == null ? 1.0 : panel.backgroundImageAlpha;
		});
		addFunction(backend.SecStr.h('283f293f2e1c0a090a3b343f36'), function(args:Array<Dynamic>):Dynamic {
			var panel:FPSCounter = backend.FpsPanelApi.getPanel();
			if (panel != null) panel.resetPanel();
			return null;
		});
		addFunction(backend.SecStr.h('293f2e123f3b362e32133935340e32283f293235363e29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.healthIconLow = aNum(args, 0, 20);
			game.healthIconHigh = aNum(args, 1, 80);
			game.health = game.health;
			return null;
		});
		//Health icons with 3/4+ frames: pick a frame per health band
		addFunction(backend.SecStr.h('293f2e123f3b362e32133935341c283b373f29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.setHealthIconFrames(aStr(args, 0, 'both'), aArr(args, 1));
			return null;
		});
		addFunction(backend.SecStr.h('39363f3b28123f3b362e32133935341c283b373f29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.clearHealthIconFrames(aStr(args, 0, 'both'));
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e123f3b362e32133935341c283b373f19352f342e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getHealthIconFrameCount(aStr(args, 0, 'player')) : 0;
		});
		addFunction(backend.SecStr.h('3d3f2e123f3b362e32133935341c283b373f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getHealthIconFrame(aStr(args, 0, 'player')) : 0;
		});
		addFunction(backend.SecStr.h('3d3f2e123f3b362e32133935341c283b373f29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getHealthIconBands(aStr(args, 0, 'player')) : [];
		});
		addFunction(backend.SecStr.h('293f2e123f3b362e32183b280c33293338363f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			var value:Bool = aBool(args, 0, true);
			if (game.healthBar != null) game.healthBar.visible = value;
			if (game.iconP1 != null) game.iconP1.visible = value;
			if (game.iconP2 != null) game.iconP2.visible = value;
			return null;
		});
		addFunction(backend.SecStr.h('293f2e123f3b362e32183b281b362a323b'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			var value:Float = aNum(args, 0, 1);
			if (game.healthBar != null) game.healthBar.alpha = value;
			if (game.iconP1 != null) game.iconP1.alpha = value;
			if (game.iconP2 != null) game.iconP2.alpha = value;
			return null;
		});
		addFunction(backend.SecStr.h('293f2e123f3b362e32183b280a3529332e333534'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null || game.healthBar == null) return null;
			var x:Float = aNum(args, 0);
			var y:Float = aNum(args, 1);
			game.healthBar.setPosition(x, y);
			if (game.iconP1 != null) game.iconP1.y = y - 75;
			if (game.iconP2 != null) game.iconP2.y = y - 75;
			return null;
		});
		addFunction(backend.SecStr.h('293f2e123f3b362e32183b28163f3c2e0e3508333d322e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null && game.healthBar != null) game.healthBar.leftToRight = aBool(args, 0, true);
			return null;
		});

		//Health bar visual modes (see guides/health.md)
		addFunction(backend.SecStr.h('293f2e123f3b362e32183b2817353e3f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthBarMode = aInt(args, 0, 1);
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e123f3b362e32183b2817353e3f'), function(args:Array<Dynamic>):Dynamic return PlayState.instance != null ? PlayState.instance.healthBarMode : 1);
		addFunction(backend.SecStr.h('293f2e123f3b362e32183b280a33223f36290a3f28122a'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthBarPixelsPerHp = aNum(args, 0);
			return null;
		});
		addFunction(backend.SecStr.h('293f2e123f3b362e32183b28092e283f2e39321c3b392e3528'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthBarStretchFactor = aNum(args, 0, 1);
			return null;
		});
		addFunction(backend.SecStr.h('293f2e123f3b362e32183b28173b220d333e2e32'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthBarMaxWidth = aInt(args, 0);
			return null;
		});
		addFunction(backend.SecStr.h('293f2e123f3b362e32183b280932333c2e0a33223f36290a3f28122a'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthBarShiftPixelsPerHp = aNum(args, 0, 10);
			return null;
		});
		addFunction(backend.SecStr.h('293f2e123f3b362e32183b280932333c2e173b22'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthBarShiftMax = aNum(args, 0, 220);
			return null;
		});
		addFunction(backend.SecStr.h('293f2e123f3b362e32183b2817353e3f093735352e32'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.healthBarModeSmooth = aBool(args, 0, true);
			return null;
		});

		addFunction(backend.SecStr.h('1c36221935363528'), function(args:Array<Dynamic>):Dynamic return FlxColor.fromString(aStr(args, 0, 'FFFFFF')));
		addFunction(backend.SecStr.h('3d3f2e19353635281c283537143b373f'), function(args:Array<Dynamic>):Dynamic return FlxColor.fromString(aStr(args, 0, 'FFFFFF')));
		addFunction(backend.SecStr.h('3d3f2e19353635281c283537092e2833343d'), function(args:Array<Dynamic>):Dynamic return FlxColor.fromString(aStr(args, 0, 'FFFFFF')));
		addFunction(backend.SecStr.h('3d3f2e19353635281c283537123f22'), function(args:Array<Dynamic>):Dynamic return FlxColor.fromString('#' + aStr(args, 0, 'FFFFFF')));

		addFunction(backend.SecStr.h('3b3e3e19323b283b392e3f280e351633292e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;

			var charType:Int = 0;
			switch(aStr(args, 1, 'bf').toLowerCase())
			{
				case 'dad': charType = 1;
				case 'gf' | 'girlfriend': charType = 2;
			}
			game.addCharacterToList(aStr(args, 0), charType);
			return null;
		});

		addFunction(backend.SecStr.h('2a283f393b39323f13373b3d3f'), function(args:Array<Dynamic>):Dynamic {
			Paths.image(aStr(args, 0), null, aBool(args, 1, true));
			return null;
		});
		addFunction(backend.SecStr.h('2a283f393b39323f09352f343e'), function(args:Array<Dynamic>):Dynamic {
			Paths.sound(aStr(args, 0));
			return null;
		});
		addFunction(backend.SecStr.h('2a283f393b39323f172f293339'), function(args:Array<Dynamic>):Dynamic {
			Paths.music(aStr(args, 0));
			return null;
		});

		addFunction(backend.SecStr.h('2e28333d3d3f281f2c3f342e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return false;
			game.triggerEvent(aStr(args, 0), aStr(args, 1), aStr(args, 2), Conductor.songPosition);
			return true;
		});

		addFunction(backend.SecStr.h('292e3b282e19352f342e3e352d34'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return false;
			game.startCountdown();
			return true;
		});

		addFunction(backend.SecStr.h('3f343e0935343d'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return false;
			game.KillNotes();
			game.endSong();
			return true;
		});

		addFunction(backend.SecStr.h('283f292e3b282e0935343d'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.persistentUpdate = false;
			FlxG.camera.followLerp = 0;
			PauseSubState.restartSong(aBool(args, 0));
			return true;
		});

		addFunction(backend.SecStr.h('3f22332e0935343d'), function(args:Array<Dynamic>):Dynamic {
			var skipTransition:Bool = aBool(args, 0);
			if (skipTransition)
			{
				FlxTransitionableState.skipNextTransIn = true;
				FlxTransitionableState.skipNextTransOut = true;
			}

			if (PlayState.isStoryMode) MusicBeatState.switchState(new StoryMenuState());
			else MusicBeatState.switchState(new FreeplayState());

			#if DISCORD_ALLOWED DiscordClient.resetClientID(); #end

			FlxG.sound.playMusic(Paths.music('freakyMenu'));
			PlayState.changedDifficulty = false;
			PlayState.chartingMode = false;

			var game:PlayState = PlayState.instance;
			if (game != null) game.transitioning = true;
			FlxG.camera.followLerp = 0;
			Mods.loadTopMod();
			return true;
		});

		addFunction(backend.SecStr.h('3d3f2e0935343d0a3529332e333534'), function(args:Array<Dynamic>):Dynamic return Conductor.songPosition);
	}

	/** Resolves "obj" or "obj.child" / "obj[0]" paths used by many callbacks. */
	static function resolveObjectPath(variable:String):Dynamic
	{
		if (variable == null || variable.length < 1) return null;

		var split:Array<String> = variable.split('.');
		var obj:Dynamic = LuaUtils.getObjectDirectly(split[0]);

		// Built-in menu artwork (see MenuUI) is not a state variable: "bg",
		// "songList", "week0", ... are resolved through the screen registry.
		if (obj == null) obj = menuObject(split[0]);

		if (split.length > 1)
			obj = LuaUtils.getVarInArray(LuaUtils.getPropertyLoop(split), split[split.length - 1]);
		return obj;
	}

	/**
	 * Sprites behind a target: the sprite itself, or every member when a group
	 * is passed (`songList`, `menuItems`, ...). Used by the effect APIs so a
	 * shader/blend applies to a whole list added by a script or built in.
	 */
	static function spritesOf(value:Dynamic):Array<FlxSprite>
	{
		var list:Array<FlxSprite> = [];
		if (value == null) return list;

		if (Std.isOfType(value, FlxSprite))
		{
			list.push(cast value);
			return list;
		}

		var members:Dynamic = Reflect.field(value, 'members');
		if (members == null || !Std.isOfType(members, Array)) return list;

		for (member in (cast members:Array<Dynamic>))
			if (Std.isOfType(member, FlxSprite)) list.push(cast member);

		return list;
	}

	function registerGameFunctions2():Void
	{
		addFunction(backend.SecStr.h('3d3f2e19323b283b392e3f2802'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return 0;
			switch(aStr(args, 0, 'bf').toLowerCase())
			{
				case 'dad' | 'opponent': return game.dadGroup.x;
				case 'gf' | 'girlfriend': return game.gfGroup.x;
				default: return game.boyfriendGroup.x;
			}
		});
		addFunction(backend.SecStr.h('293f2e19323b283b392e3f2802'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			var value:Float = aNum(args, 1);
			switch(aStr(args, 0, 'bf').toLowerCase())
			{
				case 'dad' | 'opponent': game.dadGroup.x = value;
				case 'gf' | 'girlfriend': game.gfGroup.x = value;
				default: game.boyfriendGroup.x = value;
			}
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e19323b283b392e3f2803'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return 0;
			switch(aStr(args, 0, 'bf').toLowerCase())
			{
				case 'dad' | 'opponent': return game.dadGroup.y;
				case 'gf' | 'girlfriend': return game.gfGroup.y;
				default: return game.boyfriendGroup.y;
			}
		});
		addFunction(backend.SecStr.h('293f2e19323b283b392e3f2803'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			var value:Float = aNum(args, 1);
			switch(aStr(args, 0, 'bf').toLowerCase())
			{
				case 'dad' | 'opponent': game.dadGroup.y = value;
				case 'gf' | 'girlfriend': game.gfGroup.y = value;
				default: game.boyfriendGroup.y = value;
			}
			return null;
		});

		addFunction(backend.SecStr.h('393b373f283b093f2e0e3b283d3f2e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;

			switch(aStr(args, 0, 'bf').trim().toLowerCase())
			{
				case 'gf' | 'girlfriend': game.moveCameraToGirlfriend();
				case 'dad' | 'opponent': game.moveCamera(true);
				default: game.moveCamera(false);
			}
			return null;
		});

		addFunction(backend.SecStr.h('293f2e193b373f283b093928353636'), function(args:Array<Dynamic>):Dynamic {
			FlxG.camera.scroll.set(aNum(args, 0) - FlxG.width / 2, aNum(args, 1) - FlxG.height / 2);
			return null;
		});
		addFunction(backend.SecStr.h('293f2e193b373f283b1c353636352d0a3533342e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.camFollow.setPosition(aNum(args, 0), aNum(args, 1));
			return null;
		});
		addFunction(backend.SecStr.h('3b3e3e193b373f283b093928353636'), function(args:Array<Dynamic>):Dynamic {
			FlxG.camera.scroll.add(aNum(args, 0), aNum(args, 1));
			return null;
		});
		addFunction(backend.SecStr.h('3b3e3e193b373f283b1c353636352d0a3533342e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.camFollow.x += aNum(args, 0);
			game.camFollow.y += aNum(args, 1);
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e193b373f283b09392835363602'), function(args:Array<Dynamic>):Dynamic return FlxG.camera.scroll.x + FlxG.width / 2);
		addFunction(backend.SecStr.h('3d3f2e193b373f283b09392835363603'), function(args:Array<Dynamic>):Dynamic return FlxG.camera.scroll.y + FlxG.height / 2);
		addFunction(backend.SecStr.h('3d3f2e193b373f283b1c353636352d02'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.camFollow.x : 0;
		});
		addFunction(backend.SecStr.h('3d3f2e193b373f283b1c353636352d03'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.camFollow.y : 0;
		});

		addFunction(backend.SecStr.h('393b373f283b09323b313f'), function(args:Array<Dynamic>):Dynamic {
			LuaUtils.cameraFromString(aStr(args, 0, 'game')).shake(aNum(args, 1), aNum(args, 2));
			return null;
		});
		addFunction(backend.SecStr.h('393b373f283b1c363b2932'), function(args:Array<Dynamic>):Dynamic {
			LuaUtils.cameraFromString(aStr(args, 0, 'game')).flash(CoolUtil.colorFromString(aStr(args, 1, 'FFFFFF')),
				aNum(args, 2), null, aBool(args, 3));
			return null;
		});
		addFunction(backend.SecStr.h('393b373f283b1c3b3e3f'), function(args:Array<Dynamic>):Dynamic {
			LuaUtils.cameraFromString(aStr(args, 0, 'game')).fade(CoolUtil.colorFromString(aStr(args, 1, '000000')),
				aNum(args, 2), aBool(args, 4), null, aBool(args, 3));
			return null;
		});

		addFunction(backend.SecStr.h('293f2e083b2e33343d0a3f28393f342e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.ratingPercent = aNum(args, 0, 1);
			game.setOnScripts('rating', game.ratingPercent);
			return null;
		});
		addFunction(backend.SecStr.h('293f2e083b2e33343d143b373f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.ratingName = aStr(args, 0, '?');
			game.setOnScripts('ratingName', game.ratingName);
			return null;
		});
		addFunction(backend.SecStr.h('293f2e083b2e33343d1c19'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;
			game.ratingFC = aStr(args, 0);
			game.setOnScripts('ratingFC', game.ratingFC);
			return null;
		});

		//Script-defined judgement windows: a 5th rating, custom timing, etc.
		addFunction(backend.SecStr.h('3b3e3e192f292e3537083b2e33343d'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return false;
			return game.addCustomRating(aStr(args, 0), aNum(args, 1), aInt(args, 2, 350), aNum(args, 3, 1),
				aStr(args, 4, null), aBool(args, 5, true));
		});
		addFunction(backend.SecStr.h('283f37352c3f192f292e3537083b2e33343d'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.removeCustomRating(aStr(args, 0)) : false;
		});
		addFunction(backend.SecStr.h('39363f3b28192f292e3537083b2e33343d29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.clearCustomRatings();
			return null;
		});
		addFunction(backend.SecStr.h('283f293f2e083b2e33343d29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.resetRatings();
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e083b2e33343d143b373f29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getRatingNames() : [];
		});
		addFunction(backend.SecStr.h('3d3f2e083b2e33343d0d33343e352d'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getRatingWindow(aStr(args, 0)) : -1;
		});
		addFunction(backend.SecStr.h('293f2e083b2e33343d0d33343e352d'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.setRatingWindow(aStr(args, 0), aNum(args, 1, -1)) : false;
		});
		addFunction(backend.SecStr.h('3d3f2e083b2e33343d093935283f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getRatingScore(aStr(args, 0)) : 0;
		});
		addFunction(backend.SecStr.h('293f2e083b2e33343d093935283f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.setRatingScore(aStr(args, 0), aInt(args, 1)) : false;
		});
		addFunction(backend.SecStr.h('3d3f2e083b2e33343d17353e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getRatingMod(aStr(args, 0)) : 1;
		});
		addFunction(backend.SecStr.h('293f2e083b2e33343d17353e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.setRatingMod(aStr(args, 0), aNum(args, 1)) : false;
		});
		addFunction(backend.SecStr.h('3d3f2e083b2e33343d13373b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getRatingImage(aStr(args, 0)) : '';
		});
		addFunction(backend.SecStr.h('293f2e083b2e33343d13373b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.setRatingImage(aStr(args, 0), aStr(args, 1)) : false;
		});
		addFunction(backend.SecStr.h('3d3f2e083b2e33343d12332e29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getRatingHits(aStr(args, 0)) : 0;
		});
		addFunction(backend.SecStr.h('293f2e083b2e33343d12332e29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.setRatingHits(aStr(args, 0), aInt(args, 1)) : false;
		});
		addFunction(backend.SecStr.h('3d3f2e083b2e33343d14352e3f092a363b2932'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getRatingNoteSplash(aStr(args, 0)) : false;
		});
		addFunction(backend.SecStr.h('293f2e083b2e33343d14352e3f092a363b2932'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.setRatingNoteSplash(aStr(args, 0), aBool(args, 1, true)) : false;
		});

		//Script-defined score ranks (the "Perfect!!" accuracy ladder)
		addFunction(backend.SecStr.h('3b3e3e192f292e3537083b3431'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.addCustomRank(aStr(args, 0), aNum(args, 1, 1)) : false;
		});
		addFunction(backend.SecStr.h('283f37352c3f083b3431'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.removeRank(aStr(args, 0)) : false;
		});
		addFunction(backend.SecStr.h('39363f3b28192f292e3537083b343129'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.clearCustomRanks();
			return null;
		});
		addFunction(backend.SecStr.h('283f293f2e083b343129'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.resetRanks();
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e083b3431143b373f29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getRankNames() : [];
		});
		addFunction(backend.SecStr.h('3d3f2e083b34311b39392f283b3923'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getRankAccuracy(aStr(args, 0)) : -1;
		});
		addFunction(backend.SecStr.h('293f2e083b34311b39392f283b3923'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.setRankAccuracy(aStr(args, 0), aNum(args, 1)) : false;
		});
		addFunction(backend.SecStr.h('3d3f2e083b34311b2e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getRankAt(aNum(args, 0)) : '?';
		});
		addFunction(backend.SecStr.h('283f3c283f2932083b3431'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.refreshRank() : false;
		});

		//Script-defined full combo badges ("SFC" / "GFC" / "FC" replacements)
		addFunction(backend.SecStr.h('3b3e3e192f292e35371c19183b3e3d3f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.addCustomFCBadge(aStr(args, 0), aInt(args, 1, 0), aNum(args, 2, -1), aInt(args, 3, 0)) : false;
		});
		addFunction(backend.SecStr.h('283f37352c3f192f292e35371c19183b3e3d3f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.removeCustomFCBadge(aStr(args, 0)) : false;
		});
		addFunction(backend.SecStr.h('39363f3b28192f292e35371c19183b3e3d3f29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.clearCustomFCBadges();
			return null;
		});
		addFunction(backend.SecStr.h('3d3f2e1c19183b3e3d3f143b373f29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getFCBadgeNames() : [];
		});
		addFunction(backend.SecStr.h('3d3f2e1c19183b3e3d3f173b22173329293f29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getFCBadgeMaxMisses(aStr(args, 0)) : -1;
		});
		addFunction(backend.SecStr.h('293f2e1c19183b3e3d3f173b22173329293f29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.setFCBadgeMaxMisses(aStr(args, 0), aInt(args, 1, -1)) : false;
		});
		addFunction(backend.SecStr.h('3d3f2e1c19183b3e3d3f1733341b39392f283b3923'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getFCBadgeMinAccuracy(aStr(args, 0)) : -1;
		});
		addFunction(backend.SecStr.h('293f2e1c19183b3e3d3f1733341b39392f283b3923'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.setFCBadgeMinAccuracy(aStr(args, 0), aNum(args, 1, -1)) : false;
		});
		addFunction(backend.SecStr.h('3d3f2e1c19183b3e3d3f0a28333528332e23'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getFCBadgePriority(aStr(args, 0)) : 0;
		});
		addFunction(backend.SecStr.h('293f2e1c19183b3e3d3f0a28333528332e23'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.setFCBadgePriority(aStr(args, 0), aInt(args, 1, 0)) : false;
		});
		addFunction(backend.SecStr.h('293f2e1c19183b3e3d3f083f2b2f33283f373f342e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.setFCBadgeRequirement(aStr(args, 0), aStr(args, 1), aInt(args, 2, 0), aInt(args, 3, -1)) : false;
		});
		addFunction(backend.SecStr.h('3d3f2e1c19183b3e3d3f17333412332e29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getFCBadgeMinHits(aStr(args, 0), aStr(args, 1)) : -1;
		});
		addFunction(backend.SecStr.h('3d3f2e1c19183b3e3d3f173b2212332e29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.getFCBadgeMaxHits(aStr(args, 0), aStr(args, 1)) : -1;
		});
		addFunction(backend.SecStr.h('39363f3b281c19183b3e3d3f083f2b2f33283f373f342e29'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.clearFCBadgeRequirements(aStr(args, 0)) : false;
		});
		addFunction(backend.SecStr.h('283f3c283f29321c19183b3e3d3f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			return game != null ? game.refreshFCBadge() : false;
		});

		addFunction(backend.SecStr.h('2f2a3e3b2e3f093935283f0e3f222e'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game != null) game.updateScoreText();
			return null;
		});

		addFunction(backend.SecStr.h('3d3f2e17352f293f02'), function(args:Array<Dynamic>):Dynamic
			return InputCompat.mouseX(LuaUtils.cameraFromString(aStr(args, 0, 'game'))));
		addFunction(backend.SecStr.h('3d3f2e17352f293f03'), function(args:Array<Dynamic>):Dynamic
			return InputCompat.mouseY(LuaUtils.cameraFromString(aStr(args, 0, 'game'))));

		addFunction(backend.SecStr.h('3d3f2e17333e2a3533342e02'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxObject = cast resolveObjectPath(aStr(args, 0));
			return obj != null ? obj.getMidpoint().x : 0;
		});
		addFunction(backend.SecStr.h('3d3f2e17333e2a3533342e03'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxObject = cast resolveObjectPath(aStr(args, 0));
			return obj != null ? obj.getMidpoint().y : 0;
		});
		addFunction(backend.SecStr.h('3d3f2e1d283b2a32333917333e2a3533342e02'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxSprite = cast resolveObjectPath(aStr(args, 0));
			return obj != null ? obj.getGraphicMidpoint().x : 0;
		});
		addFunction(backend.SecStr.h('3d3f2e1d283b2a32333917333e2a3533342e03'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxSprite = cast resolveObjectPath(aStr(args, 0));
			return obj != null ? obj.getGraphicMidpoint().y : 0;
		});
		addFunction(backend.SecStr.h('3d3f2e0939283f3f340a3529332e33353402'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxObject = cast resolveObjectPath(aStr(args, 0));
			if (obj == null) return 0;
			return obj.getScreenPosition(LuaUtils.cameraFromString(aStr(args, 1, 'game'))).x;
		});
		addFunction(backend.SecStr.h('3d3f2e0939283f3f340a3529332e33353403'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxObject = cast resolveObjectPath(aStr(args, 0));
			if (obj == null) return 0;
			return obj.getScreenPosition(LuaUtils.cameraFromString(aStr(args, 1, 'game'))).y;
		});

		addFunction(backend.SecStr.h('39323b283b392e3f281e3b34393f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return null;

			switch(aStr(args, 0, 'bf').toLowerCase())
			{
				case 'dad': if (game.dad != null) game.dad.dance();
				case 'gf' | 'girlfriend': if (game.gf != null) game.gf.dance();
				default: if (game.boyfriend != null) game.boyfriend.dance();
			}
			return null;
		});

		addFunction(backend.SecStr.h('293f2e123f3b362e32183b28193536352829'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null || game.healthBar == null) return null;

			var left:Null<FlxColor> = aStr(args, 0).length > 0 ? CoolUtil.colorFromString(aStr(args, 0)) : null;
			var right:Null<FlxColor> = aStr(args, 1).length > 0 ? CoolUtil.colorFromString(aStr(args, 1)) : null;
			game.healthBar.setColors(left, right);
			return null;
		});
		addFunction(backend.SecStr.h('293f2e0e33373f183b28193536352829'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null || game.timeBar == null) return null;

			var left:Null<FlxColor> = aStr(args, 0).length > 0 ? CoolUtil.colorFromString(aStr(args, 0)) : null;
			var right:Null<FlxColor> = aStr(args, 1).length > 0 ? CoolUtil.colorFromString(aStr(args, 1)) : null;
			game.timeBar.setColors(left, right);
			return null;
		});

		addFunction(backend.SecStr.h('3d3f2e17353e093f2e2e33343d'), function(args:Array<Dynamic>):Dynamic {
			#if MODS_ALLOWED
			var saveTag:String = aStr(args, 0);
			var modName:String = aStr(args, 1);
			if (modName.length < 1)
			{
				if (modFolder == null)
				{
					jsTrace('getModSetting: Argument #2 is null and the script is not inside a mod folder!');
					return null;
				}
				modName = modFolder;
			}
			return LuaUtils.getModSetting(saveTag, modName);
			#else
			jsTrace('getModSetting: Mods are disabled in this build!');
			return null;
			#end
		});

		addFunction(backend.SecStr.h('3e3f382f3d0a2833342e'), function(args:Array<Dynamic>):Dynamic {
			var text:String = aStr(args, 0);
			var game:PlayState = PlayState.instance;
			if (game != null) game.addTextToDebug(text, CoolUtil.colorFromString(aStr(args, 1, 'WHITE')));
			debugPrint(text);
			return null;
		});

		// Regenerates mods/docs (one markdown file per function/callback)
		addFunction(backend.SecStr.h('283f3d3f343f283b2e3f1b2a331e353929'), function(args:Array<Dynamic>):Dynamic {
			var folder:String = #if android Paths.externalModsFolder #else Paths.mods() #end;
			return backend.ApiDocs.generate(folder, aBool(args, 0, true));
		});

		addFunction(backend.SecStr.h('393635293f'), function(args:Array<Dynamic>):Dynamic {
			closed = true;
			return true;
		});

		addFunction(backend.SecStr.h('293f2e1e3f382f3d17353e3f'), function(args:Array<Dynamic>):Dynamic {
			debugMode = aBool(args, 0);
			return debugMode;
		});
	}



	// --- sprites & objects ---------------------------------------------------

	function registerSpriteFunctions():Void
	{
		addFunction(backend.SecStr.h('36353b3e1d283b2a323339'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxSprite = cast resolveObjectPath(aStr(args, 0));
			var image:String = aStr(args, 1);
			var gridX:Int = aInt(args, 2);
			var gridY:Int = aInt(args, 3);
			if (spr == null || image.length < 1) return null;

			spr.loadGraphic(Paths.image(image), gridX != 0 || gridY != 0, gridX, gridY);
			return null;
		});

		addFunction(backend.SecStr.h('36353b3e1c283b373f29'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxSprite = cast resolveObjectPath(aStr(args, 0));
			var image:String = aStr(args, 1);
			if (spr == null || image.length < 1) return null;

			LuaUtils.loadFrames(spr, image, aStr(args, 2, 'auto'));
			return null;
		});

		addFunction(backend.SecStr.h('36353b3e172f362e332a363f1c283b373f29'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxSprite = cast resolveObjectPath(aStr(args, 0));
			var images:Array<Dynamic> = aArr(args, 1);
			if (spr == null || images.length < 1) return null;

			var list:Array<String> = [];
			for (image in images) list.push(Std.string(image));
			spr.frames = Paths.getMultiAtlas(list);
			return null;
		});

		addFunction(backend.SecStr.h('3d3f2e1538303f392e15283e3f28'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxBasic = cast resolveObjectPath(aStr(args, 0));
			if (obj == null) return -1;

			var group:String = aStr(args, 1);
			if (group.length > 0)
			{
				var groupObj:Dynamic = Reflect.getProperty(LuaUtils.getTargetInstance(), group);
				if (groupObj == null) return -1;

				if (Std.isOfType(groupObj, Array)) return (cast groupObj:Array<Dynamic>).indexOf(obj);
				return Reflect.getProperty(groupObj, 'members').indexOf(obj);
			}

			var instance:Dynamic = targetInstance();
			return instance.members.indexOf(obj);
		});

		addFunction(backend.SecStr.h('293f2e1538303f392e15283e3f28'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxBasic = cast resolveObjectPath(aStr(args, 0));
			if (obj == null) return null;

			var position:Int = aInt(args, 1);
			var group:String = aStr(args, 2);
			var groupObj:Dynamic = null;

			if (group.length > 0) groupObj = Reflect.getProperty(LuaUtils.getTargetInstance(), group);
			else groupObj = targetInstance();

			if (groupObj == null || groupObj.members == null) return null;

			groupObj.remove(obj, true);
			groupObj.insert(position, obj);
			return null;
		});

		addFunction(backend.SecStr.h('373b313f162f3b092a28332e3f'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0).replace('.', '');
			if (tag.length < 1) return null;

			LuaUtils.destroyObject(tag);

			var spr:ModchartSprite = new ModchartSprite(aNum(args, 2), aNum(args, 3));
			var image:String = aStr(args, 1);
			if (image.length > 0) spr.loadGraphic(Paths.image(image));

			LuaUtils.vars().set(tag, spr);
			spr.active = true;
			return null;
		});

		addFunction(backend.SecStr.h('373b313f1b3433373b2e3f3e162f3b092a28332e3f'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0).replace('.', '');
			if (tag.length < 1) return null;

			LuaUtils.destroyObject(tag);

			var spr:ModchartSprite = new ModchartSprite(aNum(args, 2), aNum(args, 3));
			var image:String = aStr(args, 1);
			if (image.length > 0) LuaUtils.loadFrames(spr, image, aStr(args, 4, 'auto'));

			LuaUtils.vars().set(tag, spr);
			return null;
		});

		addFunction(backend.SecStr.h('373b313f1d283b2a323339'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxSprite = cast resolveObjectPath(aStr(args, 0));
			if (spr == null) return null;

			spr.makeGraphic(aInt(args, 1, 256), aInt(args, 2, 256), CoolUtil.colorFromString(aStr(args, 3, 'FFFFFF')));
			return null;
		});

		addFunction(backend.SecStr.h('3b3e3e1b3433373b2e33353418230a283f3c3322'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxSprite = cast resolveObjectPath(aStr(args, 0));
			if (spr == null || spr.animation == null) return false;

			var name:String = aStr(args, 1);
			spr.animation.addByPrefix(name, aStr(args, 2), aNum(args, 3, 24), aBool(args, 4, true));

			if (spr.animation.curAnim == null)
			{
				var dyn:Dynamic = cast spr;
				if (Reflect.field(dyn, 'playAnim') != null) dyn.playAnim(name, true);
				else spr.animation.play(name, true);
			}
			return true;
		});

		addFunction(backend.SecStr.h('3b3e3e1b3433373b2e333534'), function(args:Array<Dynamic>):Dynamic
			return LuaUtils.addAnimByIndices(aStr(args, 0), aStr(args, 1), null, arg(args, 2), aNum(args, 3, 24), aBool(args, 4, true)));

		addFunction(backend.SecStr.h('3b3e3e1b3433373b2e333534182313343e33393f29'), function(args:Array<Dynamic>):Dynamic
			return LuaUtils.addAnimByIndices(aStr(args, 0), aStr(args, 1), aStr(args, 2), arg(args, 3), aNum(args, 4, 24), aBool(args, 5)));

		addFunction(backend.SecStr.h('2a363b231b343337'), function(args:Array<Dynamic>):Dynamic {
			var obj:Dynamic = resolveObjectPath(aStr(args, 0));
			if (obj == null) return false;

			var name:String = aStr(args, 1);
			var forced:Bool = aBool(args, 2);
			var reverse:Bool = aBool(args, 3);
			var startFrame:Int = aInt(args, 4);

			if (Reflect.field(obj, 'playAnim') != null)
			{
				obj.playAnim(name, forced, reverse, startFrame);
				return true;
			}
			if (Reflect.field(obj, 'anim') != null) // FlxAnimate
			{
				obj.anim.play(name, forced, reverse, startFrame);
				return true;
			}
			if (Reflect.field(obj, 'animation') != null)
			{
				obj.animation.play(name, forced, reverse, startFrame);
				return true;
			}
			return false;
		});

		addFunction(backend.SecStr.h('3b3e3e153c3c293f2e'), function(args:Array<Dynamic>):Dynamic {
			var obj:Dynamic = resolveObjectPath(aStr(args, 0));
			if (obj == null || Reflect.field(obj, 'addOffset') == null) return false;

			obj.addOffset(aStr(args, 1), aNum(args, 2), aNum(args, 3));
			return true;
		});

		addFunction(backend.SecStr.h('293f2e0939283536361c3b392e3528'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			var obj:Dynamic = game != null ? game.getLuaObject(aStr(args, 0)) : null;
			if (obj != null)
			{
				obj.scrollFactor.set(aNum(args, 1), aNum(args, 2));
				return null;
			}

			var target:FlxObject = cast Reflect.getProperty(LuaUtils.getTargetInstance(), aStr(args, 0));
			if (target != null) target.scrollFactor.set(aNum(args, 1), aNum(args, 2));
			return null;
		});

		addFunction(backend.SecStr.h('3b3e3e162f3b092a28332e3f'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			var spr:FlxSprite = LuaUtils.vars().get(tag);
			if (spr == null) return null;

			var instance:Dynamic = targetInstance();
			var inFront:Bool = aBool(args, 1);

			if (inFront) instance.add(spr);
			else
			{
				var game:PlayState = PlayState.instance;
				if (game == null || !game.isDead)
					instance.insert(instance.members.indexOf(LuaUtils.getLowestCharacterGroup()), spr);
				else if (GameOverSubstate.instance != null)
					GameOverSubstate.instance.insert(GameOverSubstate.instance.members.indexOf(GameOverSubstate.instance.boyfriend), spr);
			}
			return null;
		});

		addFunction(backend.SecStr.h('293f2e1d283b2a3233390933203f'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxSprite = cast resolveObjectPath(aStr(args, 0));
			if (spr == null) return null;

			spr.setGraphicSize(aNum(args, 1), aNum(args, 2));
			if (aBool(args, 3, true)) spr.updateHitbox();
			return null;
		});

		addFunction(backend.SecStr.h('29393b363f1538303f392e'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxSprite = cast resolveObjectPath(aStr(args, 0));
			if (spr == null) return null;

			spr.scale.set(aNum(args, 1), aNum(args, 2));
			if (aBool(args, 3, true)) spr.updateHitbox();
			return null;
		});

		addFunction(backend.SecStr.h('2f2a3e3b2e3f12332e383522'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxSprite = cast resolveObjectPath(aStr(args, 0));
			if (spr != null) spr.updateHitbox();
			return null;
		});

		addFunction(backend.SecStr.h('283f37352c3f162f3b092a28332e3f'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			var obj:FlxSprite = cast LuaUtils.getObjectDirectly(tag);
			if (obj == null) return null;

			var group:String = aStr(args, 2);
			var groupObj:Dynamic = group.length > 0 ? LuaUtils.getObjectDirectly(group) : targetInstance();
			if (groupObj != null && groupObj.remove != null) groupObj.remove(obj, true);

			if (aBool(args, 1, true))
			{
				LuaUtils.vars().remove(tag);
				obj.destroy();
			}
			return null;
		});

		addFunction(backend.SecStr.h('362f3b092a28332e3f1f2233292e29'), function(args:Array<Dynamic>):Dynamic {
			var obj:Dynamic = LuaUtils.vars().get(aStr(args, 0));
			return obj != null && Std.isOfType(obj, FlxSprite);
		});
		addFunction(backend.SecStr.h('362f3b0e3f222e1f2233292e29'), function(args:Array<Dynamic>):Dynamic {
			var obj:Dynamic = LuaUtils.vars().get(aStr(args, 0));
			return obj != null && Std.isOfType(obj, FlxText);
		});
		addFunction(backend.SecStr.h('362f3b09352f343e1f2233292e29'), function(args:Array<Dynamic>):Dynamic {
			var obj:Dynamic = LuaUtils.vars().get('sound_' + aStr(args, 0));
			return obj != null && Std.isOfType(obj, FlxSound);
		});

		addFunction(backend.SecStr.h('293f2e1538303f392e193b373f283b'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxBasic = cast resolveObjectPath(aStr(args, 0));
			if (obj == null) return false;

			obj.cameras = [LuaUtils.cameraFromString(aStr(args, 1, 'game'))];
			return true;
		});

		addFunction(backend.SecStr.h('293f2e18363f343e17353e3f'), function(args:Array<Dynamic>):Dynamic {
			// works on a single sprite, a script image or a whole group/list
			var targets:Array<FlxSprite> = spritesOf(resolveObjectPath(aStr(args, 0)));
			if (targets.length < 1) return false;

			var blendMode = LuaUtils.blendModeFromString(aStr(args, 1));
			for (spr in targets)
				spr.blend = blendMode;
			return true;
		});

		addFunction(backend.SecStr.h('2939283f3f34193f342e3f28'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxObject = cast resolveObjectPath(aStr(args, 0));
			if (obj == null) return null;

			switch(aStr(args, 1, 'xy').trim().toLowerCase())
			{
				case 'x': obj.screenCenter(flixel.util.FlxAxes.X);
				case 'y': obj.screenCenter(flixel.util.FlxAxes.Y);
				default: obj.screenCenter(flixel.util.FlxAxes.XY);
			}
			return null;
		});

		addFunction(backend.SecStr.h('3538303f392e29152c3f28363b2a'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			var names:Array<String> = [aStr(args, 0), aStr(args, 1)];
			var objects:Array<FlxBasic> = [];

			for (name in names)
			{
				var real:FlxBasic = game != null ? game.getLuaObject(name) : null;
				if (real == null) real = Reflect.getProperty(LuaUtils.getTargetInstance(), name);
				objects.push(real);
			}

			return !objects.contains(null) && FlxG.overlap(objects[0], objects[1]);
		});

		addFunction(backend.SecStr.h('3d3f2e0a33223f361935363528'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxSprite = cast resolveObjectPath(aStr(args, 0));
			if (spr == null || spr.pixels == null) return FlxColor.BLACK;

			return spr.pixels.getPixel32(aInt(args, 1), aInt(args, 2));
		});

		// --- legacy names, kept so old mods keep working -----------------------
		addFunction(backend.SecStr.h('362f3b092a28332e3f173b313f1d283b2a323339'), function(args:Array<Dynamic>):Dynamic return callAlias('makeGraphic', args));
		addFunction(backend.SecStr.h('362f3b092a28332e3f1b3e3e1b3433373b2e33353418230a283f3c3322'), function(args:Array<Dynamic>):Dynamic return callAlias('addAnimationByPrefix', args));
		addFunction(backend.SecStr.h('362f3b092a28332e3f1b3e3e1b3433373b2e333534182313343e33393f29'), function(args:Array<Dynamic>):Dynamic return callAlias('addAnimationByIndices', args));
		addFunction(backend.SecStr.h('362f3b092a28332e3f0a363b231b3433373b2e333534'), function(args:Array<Dynamic>):Dynamic return callAlias('playAnim', args));
		addFunction(backend.SecStr.h('293f2e162f3b092a28332e3f193b373f283b'), function(args:Array<Dynamic>):Dynamic return callAlias('setObjectCamera', args));
		addFunction(backend.SecStr.h('293f2e162f3b092a28332e3f0939283536361c3b392e3528'), function(args:Array<Dynamic>):Dynamic return callAlias('setScrollFactor', args));
		addFunction(backend.SecStr.h('29393b363f162f3b092a28332e3f'), function(args:Array<Dynamic>):Dynamic return callAlias('scaleObject', args));
		addFunction(backend.SecStr.h('3b3e3e1b3433373b2e333534182313343e33393f291635352a'), function(args:Array<Dynamic>):Dynamic
			return LuaUtils.addAnimByIndices(aStr(args, 0), aStr(args, 1), aStr(args, 2), arg(args, 3), aNum(args, 4, 24), true));
		addFunction(backend.SecStr.h('3538303f392e0a363b231b3433373b2e333534'), function(args:Array<Dynamic>):Dynamic
			return callAlias('playAnim', [aStr(args, 0), aStr(args, 1), aBool(args, 2), false, aInt(args, 3)]));
		addFunction(backend.SecStr.h('39323b283b392e3f280a363b231b343337'), function(args:Array<Dynamic>):Dynamic {
			var character:String = aStr(args, 0, 'bf').toLowerCase();
			switch(character)
			{
				case 'dad': return callAlias('playAnim', ['dad', aStr(args, 1), aBool(args, 2)]);
				case 'gf' | 'girlfriend': return callAlias('playAnim', ['gf', aStr(args, 1), aBool(args, 2)]);
				default: return callAlias('playAnim', ['boyfriend', aStr(args, 1), aBool(args, 2)]);
			}
		});
		addFunction(backend.SecStr.h('3d3f2e0a28352a3f282e23162f3b092a28332e3f'), function(args:Array<Dynamic>):Dynamic {
			var obj:Dynamic = LuaUtils.getObjectDirectly(aStr(args, 0));
			return obj != null ? LuaUtils.getVarInArray(obj, aStr(args, 1)) : null;
		});
		addFunction(backend.SecStr.h('293f2e0a28352a3f282e23162f3b092a28332e3f'), function(args:Array<Dynamic>):Dynamic {
			var obj:Dynamic = LuaUtils.getObjectDirectly(aStr(args, 0));
			if (obj == null) return null;
			return LuaUtils.setVarInArray(obj, aStr(args, 1), arg(args, 2));
		});
		addFunction(backend.SecStr.h('372f2933391c3b3e3f1334'), function(args:Array<Dynamic>):Dynamic {
			if (FlxG.sound.music != null) FlxG.sound.music.fadeIn(aNum(args, 0, 1), aNum(args, 1), aNum(args, 2, 1));
			return null;
		});
		addFunction(backend.SecStr.h('372f2933391c3b3e3f152f2e'), function(args:Array<Dynamic>):Dynamic {
			if (FlxG.sound.music != null) FlxG.sound.music.fadeOut(aNum(args, 0, 1), aNum(args, 1));
			return null;
		});
		addFunction(backend.SecStr.h('2f2a3e3b2e3f12332e3835221c2835371d28352f2a'), function(args:Array<Dynamic>):Dynamic {
			var group:Dynamic = Reflect.getProperty(LuaUtils.getTargetInstance(), aStr(args, 0));
			if (group == null || group.members == null) return null;

			var index:Int = aInt(args, 1);
			if (index < 0 || index >= group.members.length) return null;

			var spr:FlxSprite = group.members[index];
			if (spr != null) spr.updateHitbox();
			return null;
		});
	}

	/** Calls another registered callback (used by the deprecated aliases). */
	function callAlias(name:String, args:Array<Dynamic>):Dynamic
	{
		var fn:Array<Dynamic>->Dynamic = callbacks.get(name);
		return fn != null ? fn(args) : null;
	}




	// --- text objects --------------------------------------------------------

	function textByTag(tag:String):FlxText
	{
		return cast resolveObjectPath(tag);
	}

	#if flxanimate
	/** FlxAnimate (Adobe Animate / texture atlas) helpers, same as the Lua API. */
	function registerAnimateFunctions():Void
	{
		addFunction(backend.SecStr.h('373b313f1c36221b3433373b2e3f092a28332e3f'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0).replace('.', '');
			if (tag.length < 1) return false;

			var variables = LuaUtils.vars();
			var lastSprite:Dynamic = variables.get(tag);
			if (lastSprite != null)
			{
				lastSprite.kill();
				if (PlayState.instance != null) PlayState.instance.remove(lastSprite);
				lastSprite.destroy();
				variables.remove(tag);
			}

			var mySprite:ModchartAnimateSprite = new ModchartAnimateSprite(aNum(args, 1), aNum(args, 2));
			var loadFolder:String = aStr(args, 3);
			if (loadFolder.length > 0) Paths.loadAnimateAtlas(mySprite, loadFolder);

			variables.set(tag, mySprite);
			mySprite.active = true;
			return true;
		});

		addFunction(backend.SecStr.h('36353b3e1b3433373b2e3f1b2e363b29'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxAnimate = cast LuaUtils.vars().get(aStr(args, 0));
			if (spr == null) return false;

			var spriteJson:String = aStr(args, 2);
			var animationJson:String = aStr(args, 3);
			Paths.loadAnimateAtlas(spr, aStr(args, 1),
				spriteJson.length > 0 ? spriteJson : null,
				animationJson.length > 0 ? animationJson : null);
			return true;
		});

		addFunction(backend.SecStr.h('3b3e3e1b3433373b2e3335341823092337383536'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxAnimate = cast LuaUtils.vars().get(aStr(args, 0));
			if (obj == null) return false;

			var animName:String = aStr(args, 1);
			obj.anim.addBySymbol(animName, aStr(args, 2), aNum(args, 3, 24), aBool(args, 4), aNum(args, 5), aNum(args, 6));
			if (obj.anim.curSymbol == null)
			{
				var modchart:ModchartAnimateSprite = cast obj;
				if (modchart != null) modchart.playAnim(animName, true);
				else obj.anim.play(animName, true);
			}
			return true;
		});

		addFunction(backend.SecStr.h('3b3e3e1b3433373b2e333534182309233738353613343e33393f29'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxAnimate = cast LuaUtils.vars().get(aStr(args, 0));
			if (obj == null) return false;

			var animName:String = aStr(args, 1);
			var indices:Dynamic = arg(args, 3);
			if (indices == null) indices = [0];
			else if (Std.isOfType(indices, String))
			{
				var parsed:Array<Int> = [];
				for (part in Std.string(indices).trim().split(','))
					parsed.push(Std.parseInt(part));
				indices = parsed;
			}

			obj.anim.addBySymbolIndices(animName, aStr(args, 2), indices, aNum(args, 4, 24), aBool(args, 5), aNum(args, 6), aNum(args, 7));
			if (obj.anim.curSymbol == null)
			{
				var modchart:ModchartAnimateSprite = cast obj;
				if (modchart != null) modchart.playAnim(animName, true);
				else obj.anim.play(animName, true);
			}
			return true;
		});
	}
	#end

	function registerTextFunctions():Void
	{
		addFunction(backend.SecStr.h('373b313f162f3b0e3f222e'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0).replace('.', '');
			if (tag.length < 1) return null;

			LuaUtils.destroyObject(tag);

			var leText:FlxText = new FlxText(aNum(args, 3), aNum(args, 4), aInt(args, 2), aStr(args, 1), 16);
			leText.setFormat(Paths.font('vcr.ttf'), 16, FlxColor.WHITE, FlxTextAlign.CENTER, FlxTextBorderStyle.OUTLINE, FlxColor.BLACK);

			var game:PlayState = PlayState.instance;
			if (game != null) leText.cameras = [game.camHUD];

			leText.scrollFactor.set();
			leText.borderSize = 2;
			LuaUtils.vars().set(tag, leText);
			return null;
		});

		addFunction(backend.SecStr.h('293f2e0e3f222e092e2833343d'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxText = textByTag(aStr(args, 0));
			if (obj == null) return false;
			obj.text = aStr(args, 1);
			return true;
		});
		addFunction(backend.SecStr.h('293f2e0e3f222e0933203f'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxText = textByTag(aStr(args, 0));
			if (obj == null) return false;
			obj.size = aInt(args, 1, 16);
			return true;
		});
		addFunction(backend.SecStr.h('293f2e0e3f222e0d333e2e32'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxText = textByTag(aStr(args, 0));
			if (obj == null) return false;
			obj.fieldWidth = aNum(args, 1);
			return true;
		});
		addFunction(backend.SecStr.h('293f2e0e3f222e123f333d322e'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxText = textByTag(aStr(args, 0));
			if (obj == null) return false;
			obj.fieldHeight = aNum(args, 1);
			return true;
		});
		addFunction(backend.SecStr.h('293f2e0e3f222e1b2f2e350933203f'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxText = textByTag(aStr(args, 0));
			if (obj == null) return false;
			obj.autoSize = aBool(args, 1);
			return true;
		});
		addFunction(backend.SecStr.h('293f2e0e3f222e1835283e3f28'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxText = textByTag(aStr(args, 0));
			if (obj == null) return false;

			CoolUtil.setTextBorderFromString(obj, aStr(args, 2, 'outline'));
			obj.borderSize = aNum(args, 1);
			return true;
		});
		addFunction(backend.SecStr.h('293f2e0e3f222e1935363528'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxText = textByTag(aStr(args, 0));
			if (obj == null) return false;
			obj.color = CoolUtil.colorFromString(aStr(args, 1, 'FFFFFF'));
			return true;
		});
		addFunction(backend.SecStr.h('293f2e0e3f222e1c35342e'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxText = textByTag(aStr(args, 0));
			if (obj == null) return false;
			obj.font = Paths.font(aStr(args, 1));
			return true;
		});
		addFunction(backend.SecStr.h('293f2e0e3f222e132e3b363339'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxText = textByTag(aStr(args, 0));
			if (obj == null) return false;
			obj.italic = aBool(args, 1);
			return true;
		});
		addFunction(backend.SecStr.h('293f2e0e3f222e1b36333d34373f342e'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxText = textByTag(aStr(args, 0));
			if (obj == null) return false;

			switch(aStr(args, 1, 'left').trim().toLowerCase())
			{
				case 'right': obj.alignment = FlxTextAlign.RIGHT;
				case 'center': obj.alignment = FlxTextAlign.CENTER;
				case 'justify': obj.alignment = FlxTextAlign.JUSTIFY;
				default: obj.alignment = FlxTextAlign.LEFT;
			}
			return true;
		});

		addFunction(backend.SecStr.h('3d3f2e0e3f222e092e2833343d'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxText = textByTag(aStr(args, 0));
			return obj != null ? obj.text : null;
		});
		addFunction(backend.SecStr.h('3d3f2e0e3f222e0933203f'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxText = textByTag(aStr(args, 0));
			return obj != null ? obj.size : -1;
		});
		addFunction(backend.SecStr.h('3d3f2e0e3f222e1c35342e'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxText = textByTag(aStr(args, 0));
			return obj != null ? obj.font : null;
		});
		addFunction(backend.SecStr.h('3d3f2e0e3f222e0d333e2e32'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxText = textByTag(aStr(args, 0));
			return obj != null ? obj.fieldWidth : 0;
		});

		addFunction(backend.SecStr.h('3b3e3e162f3b0e3f222e'), function(args:Array<Dynamic>):Dynamic {
			var text:FlxText = LuaUtils.vars().get(aStr(args, 0));
			if (text != null) targetInstance().add(text);
			return null;
		});
		addFunction(backend.SecStr.h('283f37352c3f162f3b0e3f222e'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			var variables = LuaUtils.vars();
			var text:FlxText = variables.get(tag);
			if (text == null) return null;

			var instance:Dynamic = targetInstance();
			instance.remove(text, true);

			if (aBool(args, 1, true))
			{
				text.destroy();
				variables.remove(tag);
			}
			return null;
		});
	}

	// --- sounds, dialogue & video -------------------------------------------

	static function soundByTag(tag:String):FlxSound
	{
		return LuaUtils.vars().get(LuaUtils.formatVariable('sound_$tag'));
	}

	function registerSoundFunctions():Void
	{
		addFunction(backend.SecStr.h('2a363b23172f293339'), function(args:Array<Dynamic>):Dynamic {
			FlxG.sound.playMusic(Paths.music(aStr(args, 0)), aNum(args, 1, 1), aBool(args, 2));
			return null;
		});

		addFunction(backend.SecStr.h('2a363b2309352f343e'), function(args:Array<Dynamic>):Dynamic {
			var sound:String = aStr(args, 0);
			var volume:Float = aNum(args, 1, 1);
			var tag:String = aStr(args, 2);
			var loop:Bool = aBool(args, 3);

			if (tag.length < 1)
			{
				FlxG.sound.play(Paths.sound(sound), volume);
				return null;
			}

			var originalTag:String = tag;
			tag = LuaUtils.formatVariable('sound_$tag');

			var variables = LuaUtils.vars();
			var oldSnd:FlxSound = variables.get(tag);
			if (oldSnd != null)
			{
				oldSnd.stop();
				oldSnd.destroy();
			}

			variables.set(tag, FlxG.sound.play(Paths.sound(sound), volume, loop, null, true, function()
			{
				if (!loop) variables.remove(tag);

				var game:PlayState = PlayState.instance;
				if (game != null) game.callOnScripts('onSoundFinished', [originalTag]);
			}));
			return originalTag;
		});

		addFunction(backend.SecStr.h('292e352a09352f343e'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			if (tag.length < 1)
			{
				if (FlxG.sound.music != null) FlxG.sound.music.stop();
				return null;
			}

			var snd:FlxSound = soundByTag(tag);
			if (snd != null)
			{
				snd.stop();
				LuaUtils.vars().remove(LuaUtils.formatVariable('sound_$tag'));
			}
			return null;
		});

		addFunction(backend.SecStr.h('2a3b2f293f09352f343e'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			if (tag.length < 1)
			{
				if (FlxG.sound.music != null) FlxG.sound.music.pause();
				return null;
			}

			var snd:FlxSound = soundByTag(tag);
			if (snd != null) snd.pause();
			return null;
		});

		addFunction(backend.SecStr.h('283f292f373f09352f343e'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			if (tag.length < 1)
			{
				if (FlxG.sound.music != null) FlxG.sound.music.play();
				return null;
			}

			var snd:FlxSound = soundByTag(tag);
			if (snd != null) snd.play();
			return null;
		});

		addFunction(backend.SecStr.h('29352f343e1c3b3e3f1334'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			var duration:Float = aNum(args, 1, 1);
			var fromValue:Float = aNum(args, 2);
			var toValue:Float = aNum(args, 3, 1);

			if (tag.length < 1)
			{
				if (FlxG.sound.music != null) FlxG.sound.music.fadeIn(duration, fromValue, toValue);
				return null;
			}

			var snd:FlxSound = soundByTag(tag);
			if (snd != null) snd.fadeIn(duration, fromValue, toValue);
			return null;
		});

		addFunction(backend.SecStr.h('29352f343e1c3b3e3f152f2e'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			var duration:Float = aNum(args, 1, 1);
			var toValue:Float = aNum(args, 2);

			if (tag.length < 1)
			{
				if (FlxG.sound.music != null) FlxG.sound.music.fadeOut(duration, toValue);
				return null;
			}

			var snd:FlxSound = soundByTag(tag);
			if (snd != null) snd.fadeOut(duration, toValue);
			return null;
		});

		addFunction(backend.SecStr.h('29352f343e1c3b3e3f193b34393f36'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			if (tag.length < 1)
			{
				if (FlxG.sound.music != null && FlxG.sound.music.fadeTween != null) FlxG.sound.music.fadeTween.cancel();
				return null;
			}

			var snd:FlxSound = soundByTag(tag);
			if (snd != null && snd.fadeTween != null) snd.fadeTween.cancel();
			return null;
		});

		addFunction(backend.SecStr.h('3d3f2e09352f343e0c35362f373f'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			if (tag.length < 1) return FlxG.sound.music != null ? FlxG.sound.music.volume : 0;

			var snd:FlxSound = soundByTag(tag);
			return snd != null ? snd.volume : 0;
		});

		addFunction(backend.SecStr.h('293f2e09352f343e0c35362f373f'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			var value:Float = aNum(args, 1, 1);
			if (tag.length < 1)
			{
				if (FlxG.sound.music != null) FlxG.sound.music.volume = value;
				return null;
			}

			var snd:FlxSound = soundByTag(tag);
			if (snd != null) snd.volume = value;
			return null;
		});

		addFunction(backend.SecStr.h('3d3f2e09352f343e0e33373f'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			if (tag.length < 1) return FlxG.sound.music != null ? FlxG.sound.music.time : 0;

			var snd:FlxSound = soundByTag(tag);
			return snd != null ? snd.time : 0;
		});

		addFunction(backend.SecStr.h('293f2e09352f343e0e33373f'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = aStr(args, 0);
			var value:Float = aNum(args, 1);
			if (tag.length < 1)
			{
				if (FlxG.sound.music != null) FlxG.sound.music.time = value;
				return null;
			}

			var snd:FlxSound = soundByTag(tag);
			if (snd != null) snd.time = value;
			return null;
		});

		addFunction(backend.SecStr.h('3d3f2e09352f343e0a332e3932'), function(args:Array<Dynamic>):Dynamic {
			var snd:FlxSound = soundByTag(aStr(args, 0));
			return snd != null ? snd.pitch : 1;
		});

		addFunction(backend.SecStr.h('293f2e09352f343e0a332e3932'), function(args:Array<Dynamic>):Dynamic {
			var snd:FlxSound = soundByTag(aStr(args, 0));
			if (snd == null) return null;

			var doPause:Bool = aBool(args, 2);
			var wasPlaying:Bool = snd.playing;
			if (doPause) snd.pause();

			snd.pitch = aNum(args, 1, 1);
			if (doPause && wasPlaying) snd.play();
			return null;
		});

		addFunction(backend.SecStr.h('292e3b282e1e333b36353d2f3f'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;
			if (game == null) return false;

			var dialogueFile:String = aStr(args, 0);
			var music:String = aStr(args, 1);
			var songPath:String = Paths.formatToSongPath(Song.loadedSongName);

			#if TRANSLATIONS_ALLOWED
			var path:String = Paths.getPath('data/$songPath/${dialogueFile}_${ClientPrefs.data.language}.json', TEXT);
			if (!FileSystem.exists(path)) path = Paths.getPath('data/$songPath/$dialogueFile.json', TEXT);
			#else
			var path:String = Paths.getPath('data/$songPath/$dialogueFile.json', TEXT);
			#end

			if (FileSystem.exists(path))
			{
				var shit:DialogueFile = DialogueBoxPsych.parseDialogue(path);
				if (shit != null && shit.dialogue != null && shit.dialogue.length > 0)
				{
					game.startDialogue(shit, music.length > 0 ? music : null);
					return true;
				}
				jsTrace('startDialogue: Your dialogue file is badly formatted!');
			}
			else
			{
				jsTrace('startDialogue: Dialogue file not found: $path');
				if (game.endingSong) game.endSong();
				else game.startCountdown();
			}
			return false;
		});

		addFunction(backend.SecStr.h('292e3b282e0c333e3f35'), function(args:Array<Dynamic>):Dynamic {
			var game:PlayState = PlayState.instance;

			var videoFile:String = aStr(args, 0);
			var canSkip:Bool = aBool(args, 1, true);
			var forMidSong:Bool = aBool(args, 2);
			var shouldLoop:Bool = aBool(args, 3);
			var playOnLoad:Bool = aBool(args, 4, true);
			var showHUD:Bool = aBool(args, 5);

			// Optional 7th argument: "hud" (below the HUD) or "bg"/"scene"
			// (behind the stage and the characters, a moving background).
			var layer:String = null;
			if (args.length > 6 && args[6] != null) layer = Std.string(args[6]);

			#if VIDEOS_ALLOWED
			// "name", "name.webm" or a full path all work
			var videoPath:String = Paths.videoPath(videoFile);
			if (videoPath != null && FileSystem.exists(videoPath))
			{
				// Menu scripts have no PlayState: the cutscene is attached to the
				// current menu state instead (see MenuScripts.hx).
				if (game == null) return playMenuVideo(videoFile, canSkip, shouldLoop, playOnLoad);

				if (game.videoCutscene != null)
				{
					game.remove(game.videoCutscene);
					game.videoCutscene.destroy();
					game.videoCutscene = null;
				}
				game.videoCutscene = game.startVideo(videoFile, forMidSong, canSkip, shouldLoop, playOnLoad, showHUD, layer);
				return game.videoCutscene != null;
			}

			jsTrace('startVideo: Video file not found: $videoFile');
			return false;
			#else
			if (game == null) return false;

			game.inCutscene = true;
			new FlxTimer().start(0.1, function(tmr:FlxTimer)
			{
				game.inCutscene = false;
				if (game.endingSong) game.endSong();
				else game.startCountdown();
			});
			return true;
			#end
		});
	// --- video layout (size / scale / position / fill screen) -----------------

	addFunction(backend.SecStr.h('2c333e3f351c3336360939283f3f34'), function(args:Array<Dynamic>):Dynamic {
		var g:PlayState = PlayState.instance;
		return g == null ? false : g.videoFillScreen();
	});

	addFunction(backend.SecStr.h('2c333e3f351c332e0939283f3f34'), function(args:Array<Dynamic>):Dynamic {
		var g:PlayState = PlayState.instance;
		return g == null ? false : g.videoFitScreen();
	});

	addFunction(backend.SecStr.h('293f2e0c333e3f350933203f'), function(args:Array<Dynamic>):Dynamic {
		var g:PlayState = PlayState.instance;
		return g == null ? false : g.setVideoSize(aNum(args, 0), aNum(args, 1));
	});

	addFunction(backend.SecStr.h('293f2e0c333e3f3509393b363f'), function(args:Array<Dynamic>):Dynamic {
		var g:PlayState = PlayState.instance;
		return g == null ? false : g.setVideoScale(aNum(args, 0, 1));
	});

	addFunction(backend.SecStr.h('293f2e0c333e3f350a3529'), function(args:Array<Dynamic>):Dynamic {
		var g:PlayState = PlayState.instance;
		return g == null ? false : g.setVideoPos(aNum(args, 0), aNum(args, 1));
	});

	addFunction(backend.SecStr.h('293f2e0c333e3f351b2f2e35163b23352f2e'), function(args:Array<Dynamic>):Dynamic {
		var g:PlayState = PlayState.instance;
		if (g == null) return false;

		var on:Bool = aBool(args, 0, true);
		var mode:String = null;
		if (args.length > 1 && args[1] != null) mode = Std.string(args[1]);

		return g.setVideoAutoLayout(on, mode);
	});

	addFunction(backend.SecStr.h('293f2e0c333e3f351b362a323b'), function(args:Array<Dynamic>):Dynamic {

		var g:PlayState = PlayState.instance;
		return g == null ? false : g.setVideoAlpha(aNum(args, 0, 1));
	});

	addFunction(backend.SecStr.h('3d3f2e0c333e3f351b362a323b'), function(args:Array<Dynamic>):Dynamic {
		var g:PlayState = PlayState.instance;
		return g == null ? 0 : g.getVideoAlpha();
	});

	addFunction(backend.SecStr.h('3d3f2e0c333e3f35163b23352f2e'), function(args:Array<Dynamic>):Dynamic {
		var g:PlayState = PlayState.instance;
		return g == null ? '{}' : g.getVideoLayout();
	});

	// --- video state (pause / finished) --------------------------------------

	addFunction(backend.SecStr.h('2a3b2f293f0c333e3f35'), function(args:Array<Dynamic>):Dynamic {
		var g:PlayState = PlayState.instance;
		if (g == null) return false;
		g.pauseVideo();
		return true;
	});

	addFunction(backend.SecStr.h('283f292f373f0c333e3f35'), function(args:Array<Dynamic>):Dynamic {
		var g:PlayState = PlayState.instance;
		if (g == null) return false;
		g.resumeVideo();
		return true;
	});

	addFunction(backend.SecStr.h('33290c333e3f350a363b2333343d'), function(args:Array<Dynamic>):Dynamic {
		var g:PlayState = PlayState.instance;
		return g != null && g.isVideoPlaying();
	});

	addFunction(backend.SecStr.h('3d3f2e0c333e3f35143b373f'), function(args:Array<Dynamic>):Dynamic {
		var g:PlayState = PlayState.instance;
		return g == null ? '' : g.getVideoName();
	});

	addFunction(backend.SecStr.h('3d3f2e163b292e1c33343329323f3e0c333e3f35'), function(args:Array<Dynamic>):Dynamic {
		var g:PlayState = PlayState.instance;
		return g == null ? '' : g.getLastFinishedVideo();
	});

	addFunction(backend.SecStr.h('33290c333e3f351c33343329323f3e'), function(args:Array<Dynamic>):Dynamic {
		var g:PlayState = PlayState.instance;
		if (g == null) return false;

		var name:String = null;
		if (args.length > 0 && args[0] != null) name = Std.string(args[0]);

		return g.isVideoFinished(name);
	});

	// --- physics (Chipmunk2D) ------------------------------------------------

	addFunction(backend.SecStr.h('2a3223290d3528363e19283f3b2e3f'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.worldCreate(aNum(args, 0), aNum(args, 1, 900));
	});

	addFunction(backend.SecStr.h('2a3223290d3528363e1c283f3f'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.worldFree(Std.int(aNum(args, 0)));
		return true;
	});

	addFunction(backend.SecStr.h('2a3223290d3528363e093f2e1d283b2c332e23'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.worldSetGravity(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2));
		return true;
	});

	addFunction(backend.SecStr.h('2a3223290d3528363e093f2e132e3f283b2e33353429'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.worldSetIterations(Std.int(aNum(args, 0)), Std.int(aNum(args, 1, 10)));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329092e3f2a'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.worldStep(Std.int(aNum(args, 0)), aNum(args, 1, 1.0 / 60.0));
		return true;
	});

	addFunction(backend.SecStr.h('2a32232918353e2319352f342e'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.bodyCount(Std.int(aNum(args, 0)));
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e19332839363f'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.addCircle(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2),
			aNum(args, 3, 8), aNum(args, 4, 1));
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e183522'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.addBox(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2),
			aNum(args, 3, 32), aNum(args, 4, 32), aNum(args, 5), aNum(args, 6, 1));
	});

	addFunction(backend.SecStr.h('2a322329083f37352c3f'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.remove(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)));
	});

	addFunction(backend.SecStr.h('2a322329093f2e0a3529'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setPos(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2), aNum(args, 3));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e1b343d363f'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setAngle(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e0c3f363539332e23'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setVelocity(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2), aNum(args, 3));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e1b343d2f363b280c3f363539332e23'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setAngularVelocity(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e1c2833392e333534'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setFriction(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2, 0.7));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e1f363b292e3339332e23'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setElasticity(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2, 0.2));
		return true;
	});

	addFunction(backend.SecStr.h('2a3223291b2a2a362313372a2f36293f'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.applyImpulse(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2), aNum(args, 3));
		return true;
	});

	addFunction(backend.SecStr.h('2a3223291b2a2a36231c3528393f'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.applyForce(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2), aNum(args, 3));
		return true;
	});

	addFunction(backend.SecStr.h('2a3223291d3f2e0e283b34293c352837'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.getTransform(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)));
	});

	addFunction(backend.SecStr.h('2a322329083f3b3e1b3636'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.readAll(Std.int(aNum(args, 0)), Std.int(aNum(args, 1, 512)));
	});

	addFunction(backend.SecStr.h('2a322329163b292e1f28283528'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.lastError();
	});

	// --- physics deformation / squash-stretch --------------------------------

	addFunction(backend.SecStr.h('2a322329093f2e19332839363f083b3e332f29'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setCircleRadius(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2, 8));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e1835220933203f'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setBoxSize(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2, 32), aNum(args, 3, 32));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e173b2929'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setMass(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2, 1));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e09393b363f'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setScale(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2, 1), aNum(args, 3, 1));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e1b2f2e35092b2f3b2932'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setAutoSquash(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)),
			aNum(args, 2, 0.002), aNum(args, 3, 1.6));
		return true;
	});

	addFunction(backend.SecStr.h('2a3223291d3f2e13372a3b392e'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.getImpact(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)));
	});

	addFunction(backend.SecStr.h('2a32232919363f3b2813372a3b392e'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.clearImpact(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)));
		return true;
	});

	// --- physics: custom shapes / compound hit boxes -------------------------

	addFunction(backend.SecStr.h('2a3223291b3e3e18353e23'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.addBody(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3, 1));
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e0a353623'), function(args:Array<Dynamic>):Dynamic {
		var flat:Array<Float> = [];
		if (args.length > 3 && Std.isOfType(args[3], Array))
		{
			for (v in (args[3]:Array<Dynamic>)) flat.push(cast v);
		}

		return backend.Physics.addPolygon(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), flat, aNum(args, 4, 1));
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e0e28333b343d363f'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.addTriangle(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3, 32), aNum(args, 4, 1));
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e123f223b3d3534'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.addHexagon(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3, 32), aNum(args, 4, 1));
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e083f3d2f363b28'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.addRegular(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3, 32), Std.int(aNum(args, 4, 6)), aNum(args, 5, 1));
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e092e3b28'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.addStar(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3, 40), aNum(args, 4, 18), Std.int(aNum(args, 5, 5)), aNum(args, 6, 1));
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e193b2a292f363f'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.addCapsule(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3, 40), aNum(args, 4, 80), aNum(args, 5, 1));
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e1f3636332a293f'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.addEllipse(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3, 64), aNum(args, 4, 40), aNum(args, 5, 1));
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e0e283b2a3f2035333e'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.addTrapezoid(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2),
			aNum(args, 3, 40), aNum(args, 4, 80), aNum(args, 5, 40), aNum(args, 6, 1));
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e08333d322e0e28333b343d363f'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.addRightTriangle(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3, 40), aNum(args, 4, 40), aNum(args, 5, 1));
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e1e333b3735343e'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.addDiamond(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3, 60), aNum(args, 4, 60), aNum(args, 5, 1));
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e1928352929'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.addCross(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3, 80), aNum(args, 4, 24), aNum(args, 5, 1));
	});

	addFunction(backend.SecStr.h('2a32232909323b2a3f143b373f29'), function(args:Array<Dynamic>):Dynamic {
		return haxe.Json.stringify(backend.Physics.shapeNames());
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e09323b2a3f19332839363f'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.addShapeCircle(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2), aNum(args, 3), aNum(args, 4, 8));
		return true;
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e09323b2a3f183522'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.addShapeBox(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2), aNum(args, 3), aNum(args, 4, 32), aNum(args, 5, 32), aNum(args, 6));
		return true;
	});

	addFunction(backend.SecStr.h('2a3223291b3e3e09323b2a3f0a353623'), function(args:Array<Dynamic>):Dynamic {
		var flat:Array<Float> = [];
		if (args.length > 2 && Std.isOfType(args[2], Array))
		{
			for (v in (args[2]:Array<Dynamic>)) flat.push(cast v);
		}

		backend.Physics.addShapePoly(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), flat,
			aNum(args, 3), aNum(args, 4), aNum(args, 5));
		return true;
	});

	addFunction(backend.SecStr.h('2a32232909323b2a3f19352f342e'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.shapeCount(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)));
	});

	addFunction(backend.SecStr.h('2a32232919363f3b2809323b2a3f29'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.clearShapes(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)));
		return true;
	});

	// --- physics: real-world states -----------------------------------------

	addFunction(backend.SecStr.h('2a322329093f2e18353e230e232a3f'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setBodyType(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), Std.int(aNum(args, 2)));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e1e3f3429332e23'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setDensity(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2, 1));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e1d283b2c332e2309393b363f'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setGravityScale(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2, 1));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e1633343f3b281e3b372a33343d'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setLinearDamping(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2, 0.5));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e0c3f363539332e23163337332e'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setVelocityLimit(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aNum(args, 2, 0));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e09363f3f2a33343d'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setSleeping(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aBool(args, 2, true));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e093f34293528'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setSensor(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)), aBool(args, 2, true));
		return true;
	});

	addFunction(backend.SecStr.h('2a322329093f2e1c33362e3f28'), function(args:Array<Dynamic>):Dynamic {
		backend.Physics.setFilter(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)),
			Std.int(aNum(args, 2)), Std.int(aNum(args, 3, -1)), Std.int(aNum(args, 4, -1)));
		return true;
	});

	addFunction(backend.SecStr.h('2a3223290b2f3f28230a3533342e'), function(args:Array<Dynamic>):Dynamic {
		return backend.Physics.queryPoint(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2));
	});

	// --- advanced math (cglm + perlin) ---------------------------------------

	addFunction(backend.SecStr.h('370c3f39691b3e3e'), function(args:Array<Dynamic>):Dynamic {
		return backend.MathX.v3add(aNum(args, 0), aNum(args, 1), aNum(args, 2), aNum(args, 3), aNum(args, 4), aNum(args, 5));
	});
	addFunction(backend.SecStr.h('370c3f3969092f38'), function(args:Array<Dynamic>):Dynamic {
		return backend.MathX.v3sub(aNum(args, 0), aNum(args, 1), aNum(args, 2), aNum(args, 3), aNum(args, 4), aNum(args, 5));
	});
	addFunction(backend.SecStr.h('370c3f396909393b363f'), function(args:Array<Dynamic>):Dynamic {
		return backend.MathX.v3scale(aNum(args, 0), aNum(args, 1), aNum(args, 2), aNum(args, 3, 1));
	});
	addFunction(backend.SecStr.h('370c3f39691928352929'), function(args:Array<Dynamic>):Dynamic {
		return backend.MathX.v3cross(aNum(args, 0), aNum(args, 1), aNum(args, 2), aNum(args, 3), aNum(args, 4), aNum(args, 5));
	});
	addFunction(backend.SecStr.h('370c3f3969163f282a'), function(args:Array<Dynamic>):Dynamic {
		return backend.MathX.v3lerp(aNum(args, 0), aNum(args, 1), aNum(args, 2), aNum(args, 3), aNum(args, 4), aNum(args, 5), aNum(args, 6));
	});
	addFunction(backend.SecStr.h('370c3f39691e352e'), function(args:Array<Dynamic>):Dynamic {
		return backend.MathX.v3dot(aNum(args, 0), aNum(args, 1), aNum(args, 2), aNum(args, 3), aNum(args, 4), aNum(args, 5));
	});
	addFunction(backend.SecStr.h('370c3f3969163f34'), function(args:Array<Dynamic>):Dynamic {
		return backend.MathX.v3len(aNum(args, 0), aNum(args, 1), aNum(args, 2));
	});
	addFunction(backend.SecStr.h('370c3f396914352837'), function(args:Array<Dynamic>):Dynamic {
		return backend.MathX.v3norm(aNum(args, 0), aNum(args, 1), aNum(args, 2));
	});

	addFunction(backend.SecStr.h('37173b2e6e143f2d'), function(args:Array<Dynamic>):Dynamic {
		return backend.MathX.mat4New();
	});
	addFunction(backend.SecStr.h('37173b2e6e1c283f3f'), function(args:Array<Dynamic>):Dynamic {
		backend.MathX.mat4Free(Std.int(aNum(args, 0)));
		return true;
	});
	addFunction(backend.SecStr.h('37173b2e6e133e3f342e332e23'), function(args:Array<Dynamic>):Dynamic {
		backend.MathX.mat4Identity(Std.int(aNum(args, 0)));
		return true;
	});
	addFunction(backend.SecStr.h('37173b2e6e093f2e'), function(args:Array<Dynamic>):Dynamic {
		var values:Array<Float> = [];
		for (i in 1...17) values.push(aNum(args, i));
		backend.MathX.mat4Set(Std.int(aNum(args, 0)), values);
		return true;
	});
	addFunction(backend.SecStr.h('37173b2e6e172f36'), function(args:Array<Dynamic>):Dynamic {
		backend.MathX.mat4Mul(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)));
		return true;
	});
	addFunction(backend.SecStr.h('37173b2e6e0e283b3429363b2e3f'), function(args:Array<Dynamic>):Dynamic {
		backend.MathX.mat4Translate(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3));
		return true;
	});
	addFunction(backend.SecStr.h('37173b2e6e09393b363f'), function(args:Array<Dynamic>):Dynamic {
		backend.MathX.mat4Scale(Std.int(aNum(args, 0)), aNum(args, 1, 1), aNum(args, 2, 1), aNum(args, 3, 1));
		return true;
	});
	addFunction(backend.SecStr.h('37173b2e6e08352e3b2e3f'), function(args:Array<Dynamic>):Dynamic {
		backend.MathX.mat4Rotate(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2, 0), aNum(args, 3, 0), aNum(args, 4, 1));
		return true;
	});
	addFunction(backend.SecStr.h('37173b2e6e0a3f28292a3f392e332c3f'), function(args:Array<Dynamic>):Dynamic {
		backend.MathX.mat4Perspective(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3, 0.1), aNum(args, 4, 1000));
		return true;
	});
	addFunction(backend.SecStr.h('37173b2e6e15282e3235'), function(args:Array<Dynamic>):Dynamic {
		backend.MathX.mat4Ortho(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3), aNum(args, 4), aNum(args, 5, -1000), aNum(args, 6, 1000));
		return true;
	});
	addFunction(backend.SecStr.h('37173b2e6e163535311b2e'), function(args:Array<Dynamic>):Dynamic {
		backend.MathX.mat4LookAt(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3),
			aNum(args, 4), aNum(args, 5), aNum(args, 6), aNum(args, 7, 0), aNum(args, 8, 1), aNum(args, 9, 0));
		return true;
	});
	addFunction(backend.SecStr.h('37173b2e6e172f360c69'), function(args:Array<Dynamic>):Dynamic {
		return backend.MathX.mat4MulV3(Std.int(aNum(args, 0)), aNum(args, 1), aNum(args, 2), aNum(args, 3));
	});

	addFunction(backend.SecStr.h('37173b2e6e19352a23'), function(args:Array<Dynamic>):Dynamic {
		backend.MathX.mat4Copy(Std.int(aNum(args, 0)), Std.int(aNum(args, 1)));
		return true;
	});
	addFunction(backend.SecStr.h('37173b2e6e1d3f2e'), function(args:Array<Dynamic>):Dynamic {
		return backend.MathX.mat4Get(Std.int(aNum(args, 0)));
	});

	addFunction(backend.SecStr.h('2a3f2836333468'), function(args:Array<Dynamic>):Dynamic {
		return backend.MathX.perlin2(aNum(args, 0), aNum(args, 1));
	});
	addFunction(backend.SecStr.h('2a3f2836333469'), function(args:Array<Dynamic>):Dynamic {
		return backend.MathX.perlin3(aNum(args, 0), aNum(args, 1), aNum(args, 2));
	});
	addFunction(backend.SecStr.h('3c383768'), function(args:Array<Dynamic>):Dynamic {
		return backend.MathX.fbm2(aNum(args, 0), aNum(args, 1), Std.int(aNum(args, 2, 4)));
	});
	}





	static function resolveClass(className:String):Dynamic
	{
		if (className == null || className.length < 1) return null;

		switch (className)
		{
			case 'PlayState' | 'game' | 'instance': return PlayState.instance;
			case 'ClientPrefs': return ClientPrefs;
			case 'FlxG': return FlxG;
			default: return Type.resolveClass(className);
		}
	}

	static function groupMembers(group:String):Dynamic
	{
		var obj:Dynamic = LuaUtils.getObjectDirectly(group);
		if (obj == null) return null;
		if (obj.members != null) return obj.members;
		if (Std.isOfType(obj, Array)) return obj;
		return null;
	}

	function registerReflectionFunctions():Void
	{
		addFunction(backend.SecStr.h('3d3f2e0a28352a3f282e23'), function(args:Array<Dynamic>):Dynamic {
			var variable:String = aStr(args, 0);
			var allowMaps:Bool = aBool(args, 1);

			var split:Array<String> = variable.split('.');
			if (split.length > 1)
				return LuaUtils.getVarInArray(LuaUtils.getPropertyLoop(split), split[split.length - 1], allowMaps);

			return LuaUtils.getVarInArray(LuaUtils.getTargetInstance(), variable, allowMaps);
		});

		addFunction(backend.SecStr.h('293f2e0a28352a3f282e23'), function(args:Array<Dynamic>):Dynamic {
			var variable:String = aStr(args, 0);
			var value:Dynamic = arg(args, 1);
			var allowMaps:Bool = aBool(args, 2);

			var split:Array<String> = variable.split('.');
			if (split.length > 1)
				return LuaUtils.setVarInArray(LuaUtils.getPropertyLoop(split), split[split.length - 1], value, allowMaps);

			return LuaUtils.setVarInArray(LuaUtils.getTargetInstance(), variable, value, allowMaps);
		});

		addFunction(backend.SecStr.h('3d3f2e0a28352a3f282e231c28353719363b2929'), function(args:Array<Dynamic>):Dynamic {
			var cl:Dynamic = resolveClass(aStr(args, 0));
			if (cl == null) return null;
			return LuaUtils.getVarInArray(cl, aStr(args, 1), aBool(args, 2));
		});

		addFunction(backend.SecStr.h('293f2e0a28352a3f282e231c28353719363b2929'), function(args:Array<Dynamic>):Dynamic {
			var cl:Dynamic = resolveClass(aStr(args, 0));
			if (cl == null) return null;
			return LuaUtils.setVarInArray(cl, aStr(args, 1), arg(args, 2), aBool(args, 3));
		});

		addFunction(backend.SecStr.h('3d3f2e0a28352a3f282e231c2835371d28352f2a'), function(args:Array<Dynamic>):Dynamic {
			var members:Dynamic = groupMembers(aStr(args, 0));
			if (members == null) return null;

			var index:Int = aInt(args, 1);
			if (index < 0 || index >= members.length) return null;

			return LuaUtils.getVarInArray(members[index], aStr(args, 2), aBool(args, 3));
		});

		addFunction(backend.SecStr.h('293f2e0a28352a3f282e231c2835371d28352f2a'), function(args:Array<Dynamic>):Dynamic {
			var members:Dynamic = groupMembers(aStr(args, 0));
			if (members == null) return null;

			var index:Int = aInt(args, 1);
			if (index < 0 || index >= members.length) return null;

			return LuaUtils.setVarInArray(members[index], aStr(args, 2), arg(args, 3), aBool(args, 4));
		});

		addFunction(backend.SecStr.h('3b3e3e0e351d28352f2a'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxBasic = cast LuaUtils.getObjectDirectly(aStr(args, 0));
			var group:Dynamic = LuaUtils.getObjectDirectly(aStr(args, 1));
			if (obj == null || group == null) return null;

			if (aBool(args, 2)) group.add(obj);
			else group.insert(0, obj);
			return null;
		});

		addFunction(backend.SecStr.h('283f37352c3f1c2835371d28352f2a'), function(args:Array<Dynamic>):Dynamic {
			var obj:FlxBasic = cast LuaUtils.getObjectDirectly(aStr(args, 0));
			var group:Dynamic = LuaUtils.getObjectDirectly(aStr(args, 1));
			if (obj == null || group == null) return null;

			group.remove(obj, aBool(args, 2));
			return null;
		});

		addFunction(backend.SecStr.h('393b3636173f2e32353e'), function(args:Array<Dynamic>):Dynamic {
			var obj:Dynamic = LuaUtils.getObjectDirectly(aStr(args, 0));
			if (obj == null) return null;

			var method:Dynamic = Reflect.field(obj, aStr(args, 1));
			if (method == null || !Reflect.isFunction(method)) return null;

			return Reflect.callMethod(obj, method, aArr(args, 2));
		});

		addFunction(backend.SecStr.h('393b3636173f2e32353e1c28353719363b2929'), function(args:Array<Dynamic>):Dynamic {
			var cl:Dynamic = resolveClass(aStr(args, 0));
			if (cl == null) return null;

			var method:Dynamic = Reflect.field(cl, aStr(args, 1));
			if (method == null || !Reflect.isFunction(method)) return null;

			return Reflect.callMethod(null, method, aArr(args, 2));
		});
		// createInstance / addInstance / instanceArg exist in the Lua API too.
		// JavaScript can hold the Haxe object directly, so no "::" markers are
		// needed: instanceArg() simply returns the stored object.
		addFunction(backend.SecStr.h('39283f3b2e3f1334292e3b34393f'), function(args:Array<Dynamic>):Dynamic {
			var variableToSave:String = aStr(args, 0).trim().replace('.', '');
			var className:String = aStr(args, 1);
			if (variableToSave.length < 1 || className.length < 1) return false;

			var variables = LuaUtils.vars();
			if (variables.get(variableToSave) != null)
			{
				jsTrace('createInstance: Variable $variableToSave is already being used and cannot be replaced!');
				return false;
			}

			var myType:Dynamic = resolveClass(className);
			if (myType == null)
			{
				jsTrace('createInstance: Class $className not found');
				return false;
			}

			var obj:Dynamic = null;
			try obj = Type.createInstance(myType, aArr(args, 2))
			catch (e:Dynamic)
			{
				jsTrace('createInstance: Failed to create $variableToSave ($e)');
				return false;
			}

			if (obj == null) return false;
			variables.set(variableToSave, obj);
			return true;
		});

		addFunction(backend.SecStr.h('3b3e3e1334292e3b34393f'), function(args:Array<Dynamic>):Dynamic {
			var objectName:String = aStr(args, 0);
			var savedObj:Dynamic = LuaUtils.vars().get(objectName);
			if (savedObj == null)
			{
				jsTrace("addInstance: Can't add what doesn't exist~ ($objectName)");
				return false;
			}

			if (aBool(args, 1)) LuaUtils.getTargetInstance().add(savedObj);
			else if (PlayState.instance != null && !PlayState.instance.isDead)
				PlayState.instance.insert(PlayState.instance.members.indexOf(LuaUtils.getLowestCharacterGroup()), savedObj);
			else if (GameOverSubstate.instance != null)
				GameOverSubstate.instance.insert(GameOverSubstate.instance.members.indexOf(GameOverSubstate.instance.boyfriend), savedObj);
			return true;
		});

		addFunction(backend.SecStr.h('3334292e3b34393f1b283d'), function(args:Array<Dynamic>):Dynamic
			return LuaUtils.vars().get(aStr(args, 0)));
	}

	// --- mouse, keyboard & gamepad -------------------------------------------

	function registerInputFunctions():Void
	{
		// Everything goes through InputCompat: physical keyboard, on-screen
		// keyboard, virtual pad, real controllers, and the first finger for the
		// mouse functions. No PlayState required, so menu scripts work too.
		addFunction(backend.SecStr.h('37352f293f19363339313f3e'), function(args:Array<Dynamic>):Dynamic
			return InputCompat.mouseJustPressed(aStr(args, 0, 'left')));
		addFunction(backend.SecStr.h('37352f293f0a283f29293f3e'), function(args:Array<Dynamic>):Dynamic
			return InputCompat.mousePressed(aStr(args, 0, 'left')));
		addFunction(backend.SecStr.h('37352f293f083f363f3b293f3e'), function(args:Array<Dynamic>):Dynamic
			return InputCompat.mouseJustReleased(aStr(args, 0, 'left')));

		addFunction(backend.SecStr.h('313f2338353b283e102f292e0a283f29293f3e'), function(args:Array<Dynamic>):Dynamic
			return InputCompat.keyboardJustPressed(aStr(args, 0)));
		addFunction(backend.SecStr.h('313f2338353b283e0a283f29293f3e'), function(args:Array<Dynamic>):Dynamic
			return InputCompat.keyboardPressed(aStr(args, 0)));
		addFunction(backend.SecStr.h('313f2338353b283e083f363f3b293f3e'), function(args:Array<Dynamic>):Dynamic
			return InputCompat.keyboardJustReleased(aStr(args, 0)));

		// Action names ("left", "note_left", "ui_accept", ...) use the player's
		// own binds; unknown names fall back to raw key names ("SPACE", "A").
		addFunction(backend.SecStr.h('313f23102f292e0a283f29293f3e'), function(args:Array<Dynamic>):Dynamic
			return InputCompat.actionJustPressed(aStr(args, 0)));
		addFunction(backend.SecStr.h('313f230a283f29293f3e'), function(args:Array<Dynamic>):Dynamic
			return InputCompat.actionPressed(aStr(args, 0)));
		addFunction(backend.SecStr.h('313f23083f363f3b293f3e'), function(args:Array<Dynamic>):Dynamic
			return InputCompat.actionJustReleased(aStr(args, 0)));

		addFunction(backend.SecStr.h('3b34231d3b373f2a3b3e102f292e0a283f29293f3e'), function(args:Array<Dynamic>):Dynamic
			return FlxG.gamepads.anyJustPressed(flixel.input.gamepad.FlxGamepadInputID.fromString(aStr(args, 0))));
		addFunction(backend.SecStr.h('3b34231d3b373f2a3b3e0a283f29293f3e'), function(args:Array<Dynamic>):Dynamic
			return FlxG.gamepads.anyPressed(flixel.input.gamepad.FlxGamepadInputID.fromString(aStr(args, 0))));
		addFunction(backend.SecStr.h('3b34231d3b373f2a3b3e083f363f3b293f3e'), function(args:Array<Dynamic>):Dynamic
			return FlxG.gamepads.anyJustReleased(flixel.input.gamepad.FlxGamepadInputID.fromString(aStr(args, 0))));

		addFunction(backend.SecStr.h('3d3b373f2a3b3e1b343b36353d02'), function(args:Array<Dynamic>):Dynamic {
			var gamepad:FlxGamepad = FlxG.gamepads.getByID(aInt(args, 0));
			if (gamepad == null) return 0.0;
			return aBool(args, 1, true) ? gamepad.analog.value.LEFT_STICK_X : gamepad.analog.value.RIGHT_STICK_X;
		});
		addFunction(backend.SecStr.h('3d3b373f2a3b3e1b343b36353d03'), function(args:Array<Dynamic>):Dynamic {
			var gamepad:FlxGamepad = FlxG.gamepads.getByID(aInt(args, 0));
			if (gamepad == null) return 0.0;
			return aBool(args, 1, true) ? gamepad.analog.value.LEFT_STICK_Y : gamepad.analog.value.RIGHT_STICK_Y;
		});
		addFunction(backend.SecStr.h('3d3b373f2a3b3e102f292e0a283f29293f3e'), function(args:Array<Dynamic>):Dynamic {
			var gamepad:FlxGamepad = FlxG.gamepads.getByID(aInt(args, 0));
			if (gamepad == null) return false;
			return Reflect.getProperty(gamepad.justPressed, aStr(args, 1).toUpperCase()) == true;
		});
		addFunction(backend.SecStr.h('3d3b373f2a3b3e0a283f29293f3e'), function(args:Array<Dynamic>):Dynamic {
			var gamepad:FlxGamepad = FlxG.gamepads.getByID(aInt(args, 0));
			if (gamepad == null) return false;
			return Reflect.getProperty(gamepad.pressed, aStr(args, 1).toUpperCase()) == true;
		});
		addFunction(backend.SecStr.h('3d3b373f2a3b3e083f363f3b293f3e'), function(args:Array<Dynamic>):Dynamic {
			var gamepad:FlxGamepad = FlxG.gamepads.getByID(aInt(args, 0));
			if (gamepad == null) return false;
			return Reflect.getProperty(gamepad.released, aStr(args, 1).toUpperCase()) == true;
		});
	}

	// --- save data, files & strings ------------------------------------------

	static function bindSave(name:String, folder:String):FlxSave
	{
		var save:FlxSave = new FlxSave();
		save.bind(name, folder);
		return save;
	}

	/** Reads a text file, applying the script-relative path rules. */
	function readScriptText(path:String, ignoreMods:Bool):String
	{
		if (path == null || path.length < 1) return null;

		var normalized:String = path.replace('\\', '/');

		// Already rooted in the project layout or on disk: keep the old behaviour
		if (isAbsoluteFilePath(normalized) || normalized.startsWith('mods/') || normalized.startsWith('assets/'))
			return Paths.readTextFile(normalized);

		if (ignoreMods) return Paths.getTextFromFile(normalized, true);

		return Paths.readTextFile(resolveReadPath(normalized));
	}

	/** Writes (or appends) a text file, creating every missing folder. */
	function writeScriptFile(path:String, content:Dynamic, append:Bool, absolute:Bool = false):Bool
	{
		if (path == null || path.length < 1) return false;

		var target:String = absolute ? path.replace('\\', '/') : resolvePath(path);
		var text:String = content == null ? '' : Std.string(content);

		#if sys
		try
		{
			createFoldersFor(folderOfPath(target));

			if (append)
			{
				var output = File.append(target, false);
				output.writeString(text);
				output.close();
			}
			else File.saveContent(target, text);

			return true;
		}
		catch (e:Dynamic)
		{
			jsTrace('${append ? 'appendFile' : 'writeFile'}: $e ($target)');
		}
		#end
		return false;
	}

	/** Lists the files of a folder, both on disk and inside the APK. */
	function listScriptFiles(folder:String, extension:String):Array<String>
	{
		var results:Array<String> = [];
		if (folder == null || folder.length < 1) return results;

		var base:String = resolveReadPath(folder);
		if (base == null || base.length < 1) return results;

		var prefix:String = base.endsWith('/') ? base : base + '/';
		var extLower:String = extension == null ? '' : extension.toLowerCase();
		if (extLower.length > 0 && !extLower.startsWith('.')) extLower = '.' + extLower;

		#if sys
		try
		{
			if (FileSystem.exists(base) && FileSystem.isDirectory(base))
			{
				for (name in FileSystem.readDirectory(base))
				{
					if (FileSystem.isDirectory(prefix + name)) continue;
					if (extLower.length > 0 && !name.toLowerCase().endsWith(extLower)) continue;
					if (!results.contains(name)) results.push(name);
				}
			}
		}
		catch (e:Dynamic) {}
		#end

		// Packed folders (`assets/shared/...`) are listed as well
		var prefixes:Array<String> = [prefix];
		if (!isAbsoluteFilePath(base) && !base.startsWith('mods/'))
		{
			var assetDir:String = Paths.getPath(folder, TEXT);
			if (!assetDir.endsWith('/')) assetDir += '/';
			if (!prefixes.contains(assetDir)) prefixes.push(assetDir);
		}

		try
		{
			for (id in Assets.list())
			{
				if (id == null) continue;

				var rest:String = null;
				for (assetPrefix in prefixes)
				{
					if (!id.startsWith(assetPrefix)) continue;
					rest = id.substr(assetPrefix.length);
					break;
				}
				if (rest == null || rest.length < 1 || rest.indexOf('/') > -1) continue;
				if (extLower.length > 0 && !rest.toLowerCase().endsWith(extLower)) continue;
				if (!results.contains(rest)) results.push(rest);
			}
		}
		catch (e:Dynamic) {}
		return results;
	}

	function registerFileFunctions():Void
	{
		addFunction(backend.SecStr.h('3334332e093b2c3f1e3b2e3b'), function(args:Array<Dynamic>):Dynamic {
			var save:FlxSave = bindSave(aStr(args, 0), aStr(args, 1, 'psychenginemods'));
			save.flush();
			return null;
		});

		addFunction(backend.SecStr.h('3c362f2932093b2c3f1e3b2e3b'), function(args:Array<Dynamic>):Dynamic {
			var save:FlxSave = bindSave(aStr(args, 0), aStr(args, 1, 'psychenginemods'));
			save.flush();
			return null;
		});

		addFunction(backend.SecStr.h('3d3f2e1e3b2e3b1c283537093b2c3f'), function(args:Array<Dynamic>):Dynamic {
			var save:FlxSave = bindSave(aStr(args, 0), 'psychenginemods');
			if (save.data == null) return arg(args, 2);

			var value:Dynamic = Reflect.field(save.data, aStr(args, 1));
			return value != null ? value : arg(args, 2);
		});

		addFunction(backend.SecStr.h('293f2e1e3b2e3b1c283537093b2c3f'), function(args:Array<Dynamic>):Dynamic {
			var save:FlxSave = bindSave(aStr(args, 0), 'psychenginemods');
			if (save.data == null) return null;

			Reflect.setField(save.data, aStr(args, 1), arg(args, 2));
			save.flush();
			return null;
		});

		addFunction(backend.SecStr.h('3f283b293f093b2c3f1e3b2e3b'), function(args:Array<Dynamic>):Dynamic {
			var save:FlxSave = bindSave(aStr(args, 0), aStr(args, 1, 'psychenginemods'));
			save.erase();
			return null;
		});

		// --- paths: all of these accept relative paths now --------------------

		addFunction(backend.SecStr.h('3d3f2e093928332a2e1e33283f392e352823'), function(args:Array<Dynamic>):Dynamic
			return scriptDirectory);

		addFunction(backend.SecStr.h('3d3f2e17353e1e33283f392e352823'), function(args:Array<Dynamic>):Dynamic
			return modFolder == null ? '' : modFolder);

		addFunction(backend.SecStr.h('283f2935362c3f0a3b2e32'), function(args:Array<Dynamic>):Dynamic
			return resolvePath(aStr(args, 0)));

		addFunction(backend.SecStr.h('39323f39311c33363f1f2233292e29'), function(args:Array<Dynamic>):Dynamic {
			var filename:String = aStr(args, 0);
			if (filename.length < 1) return false;

			// Second argument keeps the old "path is already absolute" behaviour
			if (aBool(args, 1)) return pathExists(filename.replace('\\', '/'));
			return pathExists(resolveReadPath(filename));
		});

		addFunction(backend.SecStr.h('3c33363f1f2233292e29'), function(args:Array<Dynamic>):Dynamic
			return pathExists(resolveReadPath(aStr(args, 0))));

		addFunction(backend.SecStr.h('293b2c3f1c33363f'), function(args:Array<Dynamic>):Dynamic
			return writeScriptFile(aStr(args, 0), arg(args, 1), false, aBool(args, 2)));

		addFunction(backend.SecStr.h('2d28332e3f1c33363f'), function(args:Array<Dynamic>):Dynamic
			return writeScriptFile(aStr(args, 0), arg(args, 1), false));

		addFunction(backend.SecStr.h('3b2a2a3f343e1c33363f'), function(args:Array<Dynamic>):Dynamic
			return writeScriptFile(aStr(args, 0), arg(args, 1), true));

		addFunction(backend.SecStr.h('283f3b3e1c33363f'), function(args:Array<Dynamic>):Dynamic
			return readScriptText(aStr(args, 0), false));

		addFunction(backend.SecStr.h('3d3f2e0e3f222e1c2835371c33363f'), function(args:Array<Dynamic>):Dynamic
			return readScriptText(aStr(args, 0), aBool(args, 1)));

		addFunction(backend.SecStr.h('3e3f363f2e3f1c33363f'), function(args:Array<Dynamic>):Dynamic {
			var path:String = aStr(args, 0);
			var ignoreModFolders:Bool = aBool(args, 1);
			var absolute:Bool = aBool(args, 2);
			var target:String = (absolute || ignoreModFolders) ? path.replace('\\', '/') : resolvePath(path);

			#if sys
			try
			{
				if (FileSystem.exists(target))
				{
					FileSystem.deleteFile(target);
					return true;
				}
			}
			catch (e:Dynamic) { jsTrace('deleteFile: $e ($target)'); }
			#end
			return false;
		});

		addFunction(backend.SecStr.h('39283f3b2e3f1e33283f392e352823'), function(args:Array<Dynamic>):Dynamic {
			#if sys
			try
			{
				createFoldersFor(resolvePath(aStr(args, 0)));
				return true;
			}
			catch (e:Dynamic) { jsTrace('createDirectory: $e'); }
			#end
			return false;
		});

		addFunction(backend.SecStr.h('3e3f363f2e3f1e33283f392e352823'), function(args:Array<Dynamic>):Dynamic {
			var target:String = resolvePath(aStr(args, 0));

			#if sys
			try
			{
				if (FileSystem.exists(target))
				{
					FileSystem.deleteDirectory(target);
					return true;
				}
			}
			catch (e:Dynamic) { jsTrace('deleteDirectory: $e ($target)'); }
			#end
			return false;
		});

		addFunction(backend.SecStr.h('3633292e1c33363f29'), function(args:Array<Dynamic>):Dynamic
			return listScriptFiles(aStr(args, 0), aStr(args, 1)));

		addFunction(backend.SecStr.h('3e33283f392e3528231c33363f1633292e'), function(args:Array<Dynamic>):Dynamic
			return listScriptFiles(aStr(args, 0), ''));

		addFunction(backend.SecStr.h('3d3f2e1c33363f0933203f'), function(args:Array<Dynamic>):Dynamic {
			var target:String = resolvePath(aStr(args, 0));

			#if sys
			try
			{
				if (FileSystem.exists(target)) return FileSystem.stat(target).size;
			}
			catch (e:Dynamic) {}
			#end
			return -1;
		});

		addFunction(backend.SecStr.h('292e2833343d092e3b282e290d332e32'), function(args:Array<Dynamic>):Dynamic
			return aStr(args, 0).startsWith(aStr(args, 1)));
		addFunction(backend.SecStr.h('292e2833343d1f343e290d332e32'), function(args:Array<Dynamic>):Dynamic
			return aStr(args, 0).endsWith(aStr(args, 1)));
		addFunction(backend.SecStr.h('292e2833343d092a36332e'), function(args:Array<Dynamic>):Dynamic
			return aStr(args, 0).split(aStr(args, 1)));
		addFunction(backend.SecStr.h('292e2833343d0e283337'), function(args:Array<Dynamic>):Dynamic
			return aStr(args, 0).trim());

		addFunction(backend.SecStr.h('3d3f2e083b343e353713342e'), function(args:Array<Dynamic>):Dynamic {
			var exclude:Array<Int> = [];
			var excludeText:String = aStr(args, 2);
			if (excludeText.length > 0)
			{
				for (value in excludeText.split(','))
				{
					var parsed:Null<Int> = Std.parseInt(value.trim());
					if (parsed != null) exclude.push(parsed);
				}
			}
			return FlxG.random.int(aInt(args, 0), aInt(args, 1), exclude);
		});

		addFunction(backend.SecStr.h('3d3f2e083b343e35371c36353b2e'), function(args:Array<Dynamic>):Dynamic {
			var exclude:Array<Float> = [];
			var excludeText:String = aStr(args, 2);
			if (excludeText.length > 0)
			{
				for (value in excludeText.split(','))
				{
					var parsed:Null<Float> = Std.parseFloat(value.trim());
					if (parsed != null) exclude.push(parsed);
				}
			}
			return FlxG.random.float(aNum(args, 0), aNum(args, 1, 1), exclude);
		});

		addFunction(backend.SecStr.h('3d3f2e083b343e353718353536'), function(args:Array<Dynamic>):Dynamic
			return FlxG.random.bool(aNum(args, 0, 50)));
	}

	// --- main menu -----------------------------------------------------------
	// Menu scripts (see MenuScripts.hx) use the same tag store as setProperty()
	// so anything created here can also be moved/tweened through the usual API.

	static function menuState():MusicBeatState
		return MusicBeatState.getState();

	static function currentMainMenu():MainMenuState
	{
		var state:Dynamic = MusicBeatState.getState();
		return Std.isOfType(state, MainMenuState) ? cast state : null;
	}

	#if VIDEOS_ALLOWED
	/** Cutscene started by a menu script (`startVideo` outside of a song). */
	static var menuVideo:VideoSprite = null;
	/** `'overlay'` (covers the screen) or `'background'` (behind the menu). */
	static var menuVideoMode:String = 'overlay';

	/**
	 * Plays a video on top of the current state when there is no `PlayState`
	 * (main menu and every other menu script).
	 *
	 * `background` draws the video *behind* the menu instead of covering it: the
	 * video gets its own camera right below the menu camera, so text, icons,
	 * buttons and the virtual pad stay on top. Hide the screen background with
	 * `setMenuObjectVisible('bg', false)` to see the video.
	 *
	 * `layer` keeps the video *inside* the menu: it is inserted right above the
	 * background picture and below the rest of the screen (see
	 * `placeMenuVideoLayer`), so the background is covered by the video while
	 * buttons, song rows, week rows, text and the virtual pad stay visible.
	 *
	 * `muteMusic` silences the menu BGM while the video's own audio plays and
	 * restores it as soon as the video stops (see `VideoAudio`).
	 */
	static function playMenuVideo(file:String, canSkip:Bool, loop:Bool, playOnLoad:Bool, background:Bool = false,
			muteMusic:Bool = false, layer:Bool = false):Bool
	{
		var state:MusicBeatState = MusicBeatState.getState();
		if (state == null) return false;

		// accepts "cutscene", "cutscene.webm" or a full path
		var path:String = Paths.videoPath(file);
		if (path == null) return false;

		stopMenuVideo();

		menuVideoMode = layer ? 'layer' : (background ? 'background' : 'overlay');
		menuVideo = new VideoSprite(path, false, canSkip, loop, null, (background && !layer) ? FlxG.camera : null,
			layer ? FlxG.camera : null);
		menuVideo.muteMusic = muteMusic;
		state.add(menuVideo);
		if (layer) placeMenuVideoLayer(state, menuVideo);

		if (playOnLoad) menuVideo.play();
		return true;
	}

	/**
	 * Inserts a menu video between the background picture of the screen and
	 * everything else: the deepest background elements (`bg` / `bgYellow`, or a
	 * scripted page's own picture) are pushed to the bottom of the display list
	 * and the video is placed right above them. Buttons, text, song rows, week
	 * rows and the virtual pad therefore keep drawing on top of the video.
	 */
	static function placeMenuVideoLayer(state:MusicBeatState, video:FlxBasic):Void
	{
		if (state == null || video == null) return;

		var bgs:Array<FlxBasic> = [];
		var ui:MenuUI = menuUI();
		if (ui != null)
		{
			// bgYellow is the story mode gradient under the week picture
			for (tag in ['bgYellow', 'bg'])
			{
				var obj:FlxBasic = ui.get(tag);
				if (obj == null || obj == video || bgs.contains(obj)) continue;
				if (state.members.indexOf(obj) < 0) continue;

				bgs.push(obj);
			}
		}

		var page:CustomMenuState = currentPage();
		if (page != null && page.bg != null && state.members.indexOf(page.bg) >= 0) bgs.push(page.bg);

		// keep the original stacking (the story gradient goes under its picture)
		bgs.sort(function(a:FlxBasic, b:FlxBasic):Int
			return state.members.indexOf(a) - state.members.indexOf(b));

		state.remove(video, true);

		var index:Int = 0;
		for (bg in bgs)
		{
			state.remove(bg, true);
			state.insert(index++, bg);
		}
		state.insert(index, video);
	}

	/** `true` when the current menu video is drawn behind the menu. */
	public static function menuVideoBackground():Bool
		return menuVideo != null && menuVideoMode == 'background';

	/** `true` when the current menu video sits inside the menu (menu layer). */
	public static function menuVideoLayer():Bool
		return menuVideo != null && menuVideoMode == 'layer';


	/** `true` while a menu video exists (even if it is paused). */
	public static function menuVideoPlaying():Bool
		return menuVideo != null;

	/** Destroys the menu cutscene, if one is running. Called when leaving the menu. */
	public static function stopMenuVideo():Void
	{
		menuVideoMode = 'overlay';
		if (menuVideo == null) return;

		menuVideo.destroy();
		menuVideo = null;
	}
	#end

	/** Week id from a number (list index) or an id / displayed name. */
	static function weekArg(value:Dynamic):String
	{
		if (value == null) return '';

		var text:String = Std.string(value).trim();
		if (text.length < 1) return '';

		var num:Null<Int> = Std.parseInt(text);
		if (num != null) return backend.SongList.weekIdAt(num);

		var wanted:String = text.toLowerCase();
		for (id in backend.SongList.weekIds())
		{
			if (id.toLowerCase() == wanted) return id;

			var week:WeekData = WeekData.weeksLoaded.get(id);
			if (week == null) continue;

			var name:String = Language.getPhrase('storyname_$id', week.storyName);
			if (name != null && name.toLowerCase() == wanted) return id;
			if (week.weekName != null && week.weekName.toLowerCase() == wanted) return id;
		}
		return '';
	}

	/** Song object (from `SongList`) of an index or a song name. */
	static function songArg(value:Dynamic):Dynamic
	{
		var songs:Array<Dynamic> = backend.SongList.allSongs();
		if (songs.length < 1 || value == null) return null;

		var text:String = Std.string(value).trim();
		if (text.length < 1) return null;

		var num:Null<Int> = Std.parseInt(text);
		if (num != null) return (num >= 0 && num < songs.length) ? songs[num] : null;

		var wanted:String = Paths.formatToSongPath(text);
		for (song in songs)
			if (Paths.formatToSongPath(song.song) == wanted) return song;

		return null;
	}

	/** The main menu, a scripted page, story mode or freeplay - all own clickable objects. */
	static function scriptsHost():Dynamic
	{
		var state:Dynamic = MusicBeatState.getState();
		if (Std.isOfType(state, MainMenuState) || Std.isOfType(state, CustomMenuState)
			|| Std.isOfType(state, StoryMenuState) || Std.isOfType(state, FreeplayState)) return state;

		return null;
	}

	static function currentStory():StoryMenuState
	{
		var state:Dynamic = MusicBeatState.getState();
		return Std.isOfType(state, StoryMenuState) ? cast state : null;
	}

	static function currentFreeplay():FreeplayState
	{
		var state:Dynamic = MusicBeatState.getState();
		return Std.isOfType(state, FreeplayState) ? cast state : null;
	}

	static function currentPage():CustomMenuState
	{
		var state:Dynamic = MusicBeatState.getState();
		return Std.isOfType(state, CustomMenuState) ? cast state : null;
	}

	/** Makes `spr` clickable; empty callback = leave it as decoration. */
	static function makeMenuObjectClickable(tag:String, spr:FlxSprite, callback:String):Bool
	{
		var host:Dynamic = scriptsHost();
		if (host == null || spr == null || callback == null) return false;

		var func:String = callback.trim();
		if (func.length < 1) return false;

		return host.addScriptButton(tag, spr, func);
	}

	/** Named UI registry of the current menu screen (main menu / story / freeplay). */
	static function menuUI():MenuUI
	{
		var state:Dynamic = MusicBeatState.getState();
		if (state == null) return null;

		var ui:Dynamic = null;
		if (Std.isOfType(state, MainMenuState)) ui = (cast state:MainMenuState).ui;
		else if (Std.isOfType(state, StoryMenuState)) ui = (cast state:StoryMenuState).ui;
		else if (Std.isOfType(state, FreeplayState)) ui = (cast state:FreeplayState).ui;

		return Std.isOfType(ui, MenuUI) ? cast ui : null;
	}

	/** Gesture layer of the current screen (menus and scripted pages). */
	static function menuGestures():backend.MenuGestures
	{
		var ui:MenuUI = menuUI();
		if (ui != null) return ui.gestures;

		var state:Dynamic = MusicBeatState.getState();
		if (Std.isOfType(state, CustomMenuState)) return (cast state:CustomMenuState).gestures;

		return null;
	}

	/** Boolean field of an options object (`startMenuVideo(path, {loop:true})`). */
	static function optFlag(options:Dynamic, name:String, fallback:Bool):Bool
	{
		if (options == null) return fallback;

		var value:Dynamic = Reflect.field(options, name);
		if (value == null) return fallback;
		if (Std.isOfType(value, Bool)) return cast value;

		var text:String = Std.string(value).trim().toLowerCase();
		return text == 'true' || text == '1' || text == 'yes' || text == 'on';
	}

	static function menuObject(tag:String):Dynamic
	{
		if (tag == null || tag.length < 1) return null;

		var state:MusicBeatState = MusicBeatState.getState();
		if (state == null) return null;

		var obj:Dynamic = state.variables.get(tag);
		if (obj != null) return obj;

		// built-in artwork of the current screen (see MenuUI)
		var ui:MenuUI = menuUI();
		return ui == null ? null : ui.get(tag);
	}

	static function menuSprite(tag:String):FlxSprite
	{
		var obj:Dynamic = menuObject(tag);
		if (obj == null || !Std.isOfType(obj, FlxSprite)) return null;
		return cast obj;
	}

	/** Hides/shows `tag`: built-in UI, groups and script objects all work. */
	static function setMenuTagVisible(tag:String, visible:Bool):Bool
	{
		if (tag == null || tag.length < 1) return false;

		var ui:MenuUI = menuUI();
		if (ui != null && ui.setVisible(tag, visible)) return true;

		var spr:FlxSprite = menuSprite(tag);
		if (spr == null) return false;

		spr.visible = visible;
		return true;
	}

	/** JSON-ready description of one element (`getMenuObjects`). */
	static function menuObjectInfo(tag:String, obj:FlxBasic, builtin:Bool, hidden:Bool = false,
		destroyed:Bool = false):Dynamic
	{
		var spr:FlxSprite = Std.isOfType(obj, FlxSprite) ? cast obj : null;
		return {
			tag: tag,
			builtin: builtin,
			visible: obj == null ? false : obj.visible,
			hidden: hidden,
			destroyed: destroyed,
			alpha: spr == null ? 1.0 : spr.alpha,
			x: spr == null ? 0.0 : spr.x,
			y: spr == null ? 0.0 : spr.y,
			width: spr == null ? 0.0 : spr.width,
			height: spr == null ? 0.0 : spr.height
		};
	}

	/** Every named element of the current screen (built-ins first, then scripts). */
	static function menuObjectList():Array<Dynamic>
	{
		var list:Array<Dynamic> = [];
		var state:MusicBeatState = MusicBeatState.getState();
		if (state == null) return list;

		var ui:MenuUI = menuUI();
		if (ui != null)
			for (item in ui.items)
				if (item.object != null) list.push(menuObjectInfo(item.tag, item.object, true, item.hidden, item.destroyed));

		for (tag => obj in state.variables)
		{
			if (obj == null || !Std.isOfType(obj, FlxSprite)) continue;
			if (ui != null && ui.find(tag) != null) continue;

			list.push(menuObjectInfo(tag, cast obj, false));
		}
		return list;
	}

	/** Hides or shows everything on the screen, returns how many were touched. */
	static function setAllMenuVisible(visible:Bool, includeScriptObjects:Bool):Int
	{
		var count:Int = 0;

		var ui:MenuUI = menuUI();
		if (ui != null) count += visible ? ui.showAll() : ui.hideAll();

		if (includeScriptObjects)
		{
			var state:MusicBeatState = MusicBeatState.getState();
			if (state != null)
				for (tag => obj in state.variables)
				{
					if (obj == null || !Std.isOfType(obj, FlxSprite)) continue;

					(cast obj:FlxSprite).visible = visible;
					count++;
				}
		}
		return count;
	}

	static function mainMenuItem(index:Int):FlxSprite
	{
		var menu:MainMenuState = currentMainMenu();
		return menu == null ? null : menu.getMenuItem(index);
	}

	/** Accepts an index or an option id ("freeplay", custom ids, ...). */
	static function menuIndexArg(value:Dynamic):Int
	{
		if (value == null) return -1;

		var text:String = Std.string(value).trim();
		if (text.length < 1) return -1;

		var asIndex:Null<Int> = Std.parseInt(text);
		if (asIndex != null) return asIndex;

		var menu:MainMenuState = currentMainMenu();
		return menu == null ? -1 : menu.getMenuItemIndex(text);
	}

	/** Optional number: null when the argument was not passed. */
	static function optNum(args:Array<Dynamic>, index:Int):Null<Float>
	{
		var value:Dynamic = arg(args, index);
		if (value == null) return null;

		var num:Float = Std.parseFloat(Std.string(value));
		return Math.isNaN(num) ? null : num;
	}

	static function menuColumnArg(value:Dynamic):MainMenuColumn
	{
		var text:String = (value == null ? '' : Std.string(value).toLowerCase().trim());
		return switch (text)
		{
			case 'left' | 'l': MainMenuColumn.LEFT;
			case 'right' | 'r': MainMenuColumn.RIGHT;
			default: MainMenuColumn.CENTER;
		}
	}

	/** Option id of the left/right entry ('achievements', 'options', ...). */
	static function sideOption(menu:MainMenuState, value:Dynamic):String
	{
		if (menu == null) return null;

		return switch (menuColumnArg(value))
		{
			case MainMenuColumn.LEFT: menu.leftOption;
			case MainMenuColumn.RIGHT: menu.rightOption;
			default: null;
		}
	}

	/** Loads `image` into `item`: Sparrow "prefix idle/selected" or a plain png. */
	static function applyItemImage(item:FlxSprite, image:String, prefix:String):Bool
	{
		if (item == null || image == null || image.length < 1) return false;

		var atlas:FlxAtlasFrames = null;
		try
		{
			atlas = Paths.getSparrowAtlas(image);
		}
		catch (e:Dynamic) {}

		if (atlas != null && atlas.frames != null && atlas.numFrames > 0)
		{
			var animPrefix:String = (prefix == null || prefix.length < 1) ? image : prefix;
			item.frames = atlas;
			item.animation.addByPrefix('idle', '$animPrefix idle', 24, true);
			item.animation.addByPrefix('selected', '$animPrefix selected', 24, true);
			item.animation.play('idle');
		}
		else
		{
			item.loadGraphic(Paths.image(image));
			item.animation.add('idle', [0], 0, false);
			item.animation.add('selected', [0], 0, false);
			item.animation.play('idle');
		}

		item.updateHitbox();
		return true;
	}

	/** Adds `obj` to the current state and makes it reachable as `tag`. */
	static function storeMenuObject(tag:String, obj:FlxSprite):Void
	{
		var state:MusicBeatState = MusicBeatState.getState();
		if (state == null || obj == null) return;

		state.variables.set(tag, obj);
		state.add(obj);
	}

	static function dropMenuObject(tag:String):Bool
	{
		var state:MusicBeatState = MusicBeatState.getState();
		if (state == null || tag == null || tag.length < 1) return false;

		var removed:Bool = false;

		// a page keeps its own clickable list and its own entries
		var page:CustomMenuState = currentPage();
		if (page != null)
		{
			page.removeScriptButton(tag);
			if (page.removePageItem(tag)) removed = true;
		}

		// story mode / freeplay only own clickable objects (no entry list)
		var story:StoryMenuState = currentStory();
		if (story != null && story.removeScriptButton(tag)) removed = true;

		var freeplay:FreeplayState = currentFreeplay();
		if (freeplay != null && freeplay.removeScriptButton(tag)) removed = true;

		// objects a script created live in the state variables; anything else
		// that answers to `tag` is built-in artwork of the screen (see MenuUI)
		var obj:Dynamic = state.variables.get(tag);
		if (obj == null)
		{
			var ui:MenuUI = menuUI();
			if (ui != null && ui.destroy(tag)) return true;

			return removed;
		}

		var menu:MainMenuState = currentMainMenu();
		if (menu != null)
		{
			menu.removeScriptButton(tag);

			// menu entries are owned by `menuItems`, remove them properly
			var index:Int = menu.getMenuItemIndex(tag);
			if (index > -1) return menu.removeMenuItemAt(index);
		}

		state.variables.remove(tag);
		try
		{
			state.remove(cast obj, true);
		}
		catch (e:Dynamic) {}
		return true;
	}

	static function cleanMenuTag(tag:String):String
		return tag == null ? '' : tag.replace('.', '').trim();

	/** Font for `addMenuText`: bundled CJK font first so Chinese always shows. */
	static function menuFont(?font:String):String
	{
		if (font != null && font.length > 0) return Paths.font(font);

		var cjk:String = Paths.font('NotoSansSC-Regular.otf');
		if (pathExists(cjk)) return cjk;

		return Paths.font('vcr.ttf');
	}

	static function scaleMenuSprite(spr:FlxSprite, scale:Float):Void
	{
		if (spr == null || scale == 1 || scale <= 0) return;

		spr.setGraphicSize(Std.int(spr.width * scale));
		spr.updateHitbox();
	}

	static function readBitmapData(path:String):BitmapData
	{
		#if sys
		try
		{
			if (FileSystem.exists(path)) return BitmapData.fromBytes(File.getBytes(path));
		}
		catch (e:Dynamic) {}
		#end

		try
		{
			if (Assets.exists(path)) return BitmapData.fromBytes(Assets.getBytes(path));
		}
		catch (e:Dynamic) {}
		return null;
	}

	// --- script replacements for built-in artwork ---------------------------

	/** `tagIndex('icon', 3)` -> `'icon3'`; `''` when `value` is no index. */
	static function tagIndex(prefix:String, value:Dynamic):String
	{
		if (value == null) return '';

		var num:Null<Int> = Std.parseInt(Std.string(value).trim());
		return (num == null || num < 0) ? '' : prefix + num;
	}

	/**
	 * Hides the named element and draws `image` in its place (see
	 * `MenuUI.replace`). Returns the tag of the replacement (`tag_custom`)
	 * so the script can move it, or `''` when the element does not exist.
	 */
	static function replaceMenuImage(tag:String, image:String, offsetX:Float = 0, offsetY:Float = 0,
			scale:Float = 1):String
	{
		var ui:MenuUI = menuUI();
		if (ui == null || tag.length < 1 || image.length < 1) return '';

		var spr:FlxSprite = new FlxSprite(0, 0);
		spr.loadGraphic(Paths.image(image));
		spr.antialiasing = ClientPrefs.data.antialiasing;
		spr.scrollFactor.set();
		scaleMenuSprite(spr, scale);
		spr.updateHitbox();

		return placeReplacement(ui, tag, spr, offsetX, offsetY);
	}

	/** Text twin of `replaceMenuImage`: a default-font label in the same place. */
	static function replaceMenuText(tag:String, text:String, size:Int, color:String, offsetX:Float = 0,
			offsetY:Float = 0):String
	{
		var ui:MenuUI = menuUI();
		if (ui == null || tag.length < 1) return '';

		var txt:FlxText = new FlxText(0, 0, 0, text, size);
		txt.setFormat(menuFont(null), size, CoolUtil.colorFromString(color), FlxTextAlign.LEFT,
			FlxTextBorderStyle.OUTLINE, FlxColor.BLACK);
		txt.scrollFactor.set();
		txt.antialiasing = ClientPrefs.data.antialiasing;
		txt.updateHitbox();

		return placeReplacement(ui, tag, txt, offsetX, offsetY);
	}

	/** Registers `spr` as `tag_custom` and makes it stand in for `tag`. */
	static function placeReplacement(ui:MenuUI, tag:String, spr:FlxSprite, offsetX:Float, offsetY:Float):String
	{
		var newTag:String = tag + '_custom';
		dropMenuObject(newTag);
		storeMenuObject(newTag, spr);

		if (!ui.replace(tag, spr, offsetX, offsetY, true))
		{
			dropMenuObject(newTag);
			return '';
		}
		return newTag;
	}

	/** Brings the built-in element back and frees its replacement. */
	static function restoreMenuTag(tag:String):Bool
	{
		var ui:MenuUI = menuUI();
		if (ui == null || tag.length < 1) return false;

		var had:Bool = ui.restoreObject(tag);
		dropMenuObject(tag + '_custom');

		// "restore" also undoes a plain hideMenuObject() on the same tag
		var shown:Bool = setMenuTagVisible(tag, true);
		return had || shown;
	}

	/** Tag of the object standing in for `tag`, `''` when it is the built-in. */
	static function replacementTag(tag:String):String
	{
		var ui:MenuUI = menuUI();
		return (ui != null && ui.isReplaced(tag)) ? tag + '_custom' : '';
	}

	// --- menu API ------------------------------------------------------------

	/** `menu*` helpers: add/move text and images on the main menu. */
	function registerMenuFunctions():Void
	{
		addFunction(backend.SecStr.h('3b3e3e173f342f0e3f222e'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = cleanMenuTag(aStr(args, 0));
			if (tag.length < 1) return false;

			var size:Int = aInt(args, 4, 32);
			var txt:FlxText = new FlxText(aNum(args, 2), aNum(args, 3), 0, aStr(args, 1), size);
			txt.setFormat(menuFont(aStr(args, 6)), size, CoolUtil.colorFromString(aStr(args, 5, 'FFFFFF')),
				FlxTextAlign.LEFT, FlxTextBorderStyle.OUTLINE, FlxColor.BLACK);
			txt.scrollFactor.set();
			txt.antialiasing = ClientPrefs.data.antialiasing;
			// builds the texture now so the text has a real hitbox immediately
			txt.updateHitbox();

			dropMenuObject(tag);
			storeMenuObject(tag, txt);

			// 8th argument: make the text clickable right away
			makeMenuObjectClickable(tag, txt, aStr(args, 7));
			return true;
		});

		addFunction(backend.SecStr.h('3b3e3e173f342f13373b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = cleanMenuTag(aStr(args, 0));
			var image:String = aStr(args, 1);
			if (tag.length < 1 || image.length < 1) return false;

			var spr:FlxSprite = new FlxSprite(aNum(args, 2), aNum(args, 3));
			spr.loadGraphic(Paths.image(image));
			spr.antialiasing = ClientPrefs.data.antialiasing;
			spr.scrollFactor.set();
			scaleMenuSprite(spr, aNum(args, 4, 1));
			spr.updateHitbox();

			dropMenuObject(tag);
			storeMenuObject(tag, spr);

			// 6th argument: callback name, makes the image clickable
			makeMenuObjectClickable(tag, spr, aStr(args, 5));
			return true;
		});

		addFunction(backend.SecStr.h('3b3e3e173f342f13373b3d3f1c2835371c33363f'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = cleanMenuTag(aStr(args, 0));
			if (tag.length < 1) return false;

			var bitmap:BitmapData = readBitmapData(resolvePath(aStr(args, 1)));
			if (bitmap == null) return false;

			var spr:FlxSprite = new FlxSprite(aNum(args, 2), aNum(args, 3), bitmap);
			spr.antialiasing = ClientPrefs.data.antialiasing;
			spr.scrollFactor.set();
			scaleMenuSprite(spr, aNum(args, 4, 1));
			spr.updateHitbox();

			dropMenuObject(tag);
			storeMenuObject(tag, spr);

			// 6th argument: callback name, makes the image clickable
			makeMenuObjectClickable(tag, spr, aStr(args, 5));
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f0e3f222e092e2833343d'), function(args:Array<Dynamic>):Dynamic {
			var obj:Dynamic = menuObject(aStr(args, 0));
			if (obj == null || !Std.isOfType(obj, FlxText)) return false;

			cast(obj, FlxText).text = aStr(args, 1);
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f0e3f222e1935363528'), function(args:Array<Dynamic>):Dynamic {
			var obj:Dynamic = menuObject(aStr(args, 0));
			if (obj == null || !Std.isOfType(obj, FlxText)) return false;

			cast(obj, FlxText).color = CoolUtil.colorFromString(aStr(args, 1, 'FFFFFF'));
			return true;
		});
		addFunction(backend.SecStr.h('293f2e173f342f1538303f392e0a3529'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxSprite = menuSprite(aStr(args, 0));
			if (spr == null) return false;

			spr.x = aNum(args, 1, spr.x);
			spr.y = aNum(args, 2, spr.y);
			return true;
		});

		addFunction(backend.SecStr.h('373f342f0939283f3f34193f342e3f28'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxSprite = menuSprite(aStr(args, 0));
			if (spr == null) return false;

			var axis:String = aStr(args, 1, 'x').toLowerCase();
			if (axis.indexOf('x') > -1) spr.x = (FlxG.width - spr.width) * 0.5;
			if (axis.indexOf('y') > -1) spr.y = (FlxG.height - spr.height) * 0.5;
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f1538303f392e09393b363f'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxSprite = menuSprite(aStr(args, 0));
			if (spr == null) return false;

			var scaleX:Float = aNum(args, 1, 1);
			var scaleY:Float = (arg(args, 2) == null) ? scaleX : aNum(args, 2, scaleX);
			spr.scale.set(scaleX, scaleY);
			spr.updateHitbox();
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f1538303f392e1b362a323b'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxSprite = menuSprite(aStr(args, 0));
			if (spr == null) return false;

			spr.alpha = aNum(args, 1, 1);
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f1538303f392e1b343d363f'), function(args:Array<Dynamic>):Dynamic {
			var spr:FlxSprite = menuSprite(aStr(args, 0));
			if (spr == null) return false;

			spr.angle = aNum(args, 1, 0);
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f1538303f392e0c33293338363f'), function(args:Array<Dynamic>):Dynamic
			return setMenuTagVisible(aStr(args, 0), aBool(args, 1, true)));

		addFunction(backend.SecStr.h('283f37352c3f173f342f1538303f392e'), function(args:Array<Dynamic>):Dynamic
			return dropMenuObject(aStr(args, 0)));

		// --- hiding / destroying the screen itself --------------------------
		// Every built-in element has a tag (see the docs), so a script can
		// build a completely custom screen instead of only adding to it.

		/** `hideMenuObject(tag)`: hides any built-in element or script object. */
		addFunction(backend.SecStr.h('32333e3f173f342f1538303f392e'), function(args:Array<Dynamic>):Dynamic
			return setMenuTagVisible(aStr(args, 0), false));

		/** `showMenuObject(tag)`: shows it again. */
		addFunction(backend.SecStr.h('2932352d173f342f1538303f392e'), function(args:Array<Dynamic>):Dynamic
			return setMenuTagVisible(aStr(args, 0), true));

		/** `isMenuObjectVisible(tag)`. */
		addFunction(backend.SecStr.h('3329173f342f1538303f392e0c33293338363f'), function(args:Array<Dynamic>):Dynamic {
			var obj:Dynamic = menuObject(aStr(args, 0));
			return obj == null ? false : obj.visible == true;
		});

		/** `hasMenuObject(tag)`. */
		addFunction(backend.SecStr.h('323b29173f342f1538303f392e'), function(args:Array<Dynamic>):Dynamic
			return menuObject(aStr(args, 0)) != null);

		/** `getMenuObjects()`: JSON list of the screen (tag, visible, x, y, ...). */
		addFunction(backend.SecStr.h('3d3f2e173f342f1538303f392e29'), function(args:Array<Dynamic>):Dynamic
			return Json.stringify(menuObjectList()));

		addFunction(backend.SecStr.h('3d3f2e173f342f1538303f392e19352f342e'), function(args:Array<Dynamic>):Dynamic
			return menuObjectList().length);

		/** `hideAllMenuObjects(?includeScriptObjects = true)`: returns the count. */
		addFunction(backend.SecStr.h('32333e3f1b3636173f342f1538303f392e29'), function(args:Array<Dynamic>):Dynamic
			return setAllMenuVisible(false, aBool(args, 0, true)));

		addFunction(backend.SecStr.h('2932352d1b3636173f342f1538303f392e29'), function(args:Array<Dynamic>):Dynamic
			return setAllMenuVisible(true, aBool(args, 0, true)));

		/** `restoreMenuObjects()`: back to the look the screen had on create. */
		addFunction(backend.SecStr.h('283f292e35283f173f342f1538303f392e29'), function(args:Array<Dynamic>):Dynamic {
			var ui:MenuUI = menuUI();
			return ui == null ? 0 : ui.restore();
		});

		/**
		 * `destroyMenuObject(tag)`: removes it from the screen. Script objects
		 * are freed, built-in artwork is disabled (the state still uses it) and
		 * can be brought back with `showMenuObject(tag)`.
		 */
		addFunction(backend.SecStr.h('3e3f292e283523173f342f1538303f392e'), function(args:Array<Dynamic>):Dynamic
			return dropMenuObject(aStr(args, 0)));

		// --- custom song / week icons (replace, relabel or hide) -------------

		/**
		 * `replaceMenuObject(tag, image, [offsetX, offsetY, scale])`: hides a
		 * built-in element and draws `image` in its place. The replacement
		 * follows the element (freeplay rows scroll, the story week list moves
		 * its alpha), so one call is enough.
		 *
		 * Returns the tag of the replacement (`tag + '_custom'`), or `''`.
		 */
		addFunction(backend.SecStr.h('283f2a363b393f173f342f1538303f392e'), function(args:Array<Dynamic>):Dynamic
			return replaceMenuImage(cleanMenuTag(aStr(args, 0)), aStr(args, 1), aNum(args, 2), aNum(args, 3),
				aNum(args, 4, 1)));

		/**
		 * `replaceMenuObjectText(tag, text, [size, color, offsetX, offsetY])`:
		 * same as `replaceMenuObject`, but with a default-font label.
		 */
		addFunction(backend.SecStr.h('283f2a363b393f173f342f1538303f392e0e3f222e'), function(args:Array<Dynamic>):Dynamic
			return replaceMenuText(cleanMenuTag(aStr(args, 0)), aStr(args, 1), aInt(args, 2, 32),
				aStr(args, 3, 'FFFFFF'), aNum(args, 4), aNum(args, 5)));

		/** `restoreMenuObject(tag)`: built-in element back, replacement freed. */
		addFunction(backend.SecStr.h('283f292e35283f173f342f1538303f392e'), function(args:Array<Dynamic>):Dynamic
			return restoreMenuTag(cleanMenuTag(aStr(args, 0))));

		/** `isMenuObjectReplaced(tag)`. */
		addFunction(backend.SecStr.h('3329173f342f1538303f392e083f2a363b393f3e'), function(args:Array<Dynamic>):Dynamic
			return replacementTag(cleanMenuTag(aStr(args, 0))).length > 0);

		/** `getMenuReplacement(tag)`: tag of the replacement, `''` when none. */
		addFunction(backend.SecStr.h('3d3f2e173f342f083f2a363b393f373f342e'), function(args:Array<Dynamic>):Dynamic
			return replacementTag(cleanMenuTag(aStr(args, 0))));

		// --- attachments: keep a script object glued to an element -----------

		/**
		 * `attachMenuObject(tag, targetTag, [offsetX, offsetY, followVisible])`:
		 * keeps a script object on a named element while it moves, e.g.
		 * `attachMenuObject('badge', 'song3', 600, -20)`. `followVisible`
		 * also copies the element's visibility (rows that scroll out of the
		 * freeplay draw distance).
		 */
		addFunction(backend.SecStr.h('3b2e2e3b3932173f342f1538303f392e'), function(args:Array<Dynamic>):Dynamic {
			var ui:MenuUI = menuUI();
			var spr:FlxSprite = menuSprite(cleanMenuTag(aStr(args, 0)));
			if (ui == null || spr == null) return false;

			return ui.attach(spr, cleanMenuTag(aStr(args, 1)), aNum(args, 2), aNum(args, 3), aBool(args, 4, false));
		});

		/** `detachMenuObject(tag)`: stops following, the object stays in place. */
		addFunction(backend.SecStr.h('3e3f2e3b3932173f342f1538303f392e'), function(args:Array<Dynamic>):Dynamic {
			var ui:MenuUI = menuUI();
			var spr:FlxSprite = menuSprite(cleanMenuTag(aStr(args, 0)));
			return ui == null || spr == null ? false : ui.detach(spr);
		});

		/** `isMenuObjectAttached(tag)`. */
		addFunction(backend.SecStr.h('3329173f342f1538303f392e1b2e2e3b39323f3e'), function(args:Array<Dynamic>):Dynamic {
			var ui:MenuUI = menuUI();
			var spr:FlxSprite = menuSprite(cleanMenuTag(aStr(args, 0)));
			return ui == null || spr == null ? false : ui.isAttached(spr);
		});

		/** `getMenuAttachTarget(tag)`: element it follows, `''` when free. */
		addFunction(backend.SecStr.h('3d3f2e173f342f1b2e2e3b39320e3b283d3f2e'), function(args:Array<Dynamic>):Dynamic {
			var ui:MenuUI = menuUI();
			var spr:FlxSprite = menuSprite(cleanMenuTag(aStr(args, 0)));
			return ui == null || spr == null ? '' : ui.attachTarget(spr);
		});

		// --- freeplay song icons --------------------------------------------

		/**
		 * `freeplaySetSongIcon(index, image, [scale, offsetX, offsetY])`:
		 * replaces the health icon of a freeplay song with a picture.
		 * `index` is the song list position (the same `i` as `icon<i>`).
		 * Returns the tag of the picture, `''` on error.
		 */
		addFunction(backend.SecStr.h('3c283f3f2a363b23093f2e0935343d13393534'), function(args:Array<Dynamic>):Dynamic
			return replaceMenuImage(tagIndex('icon', arg(args, 0)), aStr(args, 1), aNum(args, 3), aNum(args, 4),
				aNum(args, 2, 1)));

		/**
		 * `freeplaySetSongIconText(index, text, [size, color, offsetX, offsetY])`:
		 * replaces the icon of a freeplay song with a text label.
		 */
		addFunction(backend.SecStr.h('3c283f3f2a363b23093f2e0935343d133935340e3f222e'), function(args:Array<Dynamic>):Dynamic
			return replaceMenuText(tagIndex('icon', arg(args, 0)), aStr(args, 1), aInt(args, 2, 32),
				aStr(args, 3, 'FFFFFF'), aNum(args, 4), aNum(args, 5)));

		/** `freeplaySetSongIconVisible(index, visible)`: hides / shows the icon. */
		addFunction(backend.SecStr.h('3c283f3f2a363b23093f2e0935343d133935340c33293338363f'), function(args:Array<Dynamic>):Dynamic
			return setMenuTagVisible(tagIndex('icon', arg(args, 0)), aBool(args, 1, true)));

		/** `freeplayRestoreSongIcon(index)`: built-in icon back. */
		addFunction(backend.SecStr.h('3c283f3f2a363b23083f292e35283f0935343d13393534'), function(args:Array<Dynamic>):Dynamic
			return restoreMenuTag(tagIndex('icon', arg(args, 0))));

		/** `freeplayIsSongIconReplaced(index)`. */
		addFunction(backend.SecStr.h('3c283f3f2a363b2313290935343d13393534083f2a363b393f3e'), function(args:Array<Dynamic>):Dynamic
			return replacementTag(tagIndex('icon', arg(args, 0))).length > 0);

		// --- story mode week icons ------------------------------------------

		/**
		 * `storySetWeekIcon(index, image, [scale, offsetX, offsetY])`:
		 * replaces one of the three week characters shown in story mode
		 * (`index` 0-2, the same `i` as `character<i>`).
		 */
		addFunction(backend.SecStr.h('292e352823093f2e0d3f3f3113393534'), function(args:Array<Dynamic>):Dynamic
			return replaceMenuImage(tagIndex('character', arg(args, 0)), aStr(args, 1), aNum(args, 3),
				aNum(args, 4), aNum(args, 2, 1)));

		/** `storySetWeekIconText(index, text, [size, color, offsetX, offsetY])`. */
		addFunction(backend.SecStr.h('292e352823093f2e0d3f3f31133935340e3f222e'), function(args:Array<Dynamic>):Dynamic
			return replaceMenuText(tagIndex('character', arg(args, 0)), aStr(args, 1), aInt(args, 2, 32),
				aStr(args, 3, 'FFFFFF'), aNum(args, 4), aNum(args, 5)));

		/** `storySetWeekIconVisible(index, visible)`. */
		addFunction(backend.SecStr.h('292e352823093f2e0d3f3f31133935340c33293338363f'), function(args:Array<Dynamic>):Dynamic
			return setMenuTagVisible(tagIndex('character', arg(args, 0)), aBool(args, 1, true)));

		/** `storyRestoreWeekIcon(index)`. */
		addFunction(backend.SecStr.h('292e352823083f292e35283f0d3f3f3113393534'), function(args:Array<Dynamic>):Dynamic
			return restoreMenuTag(tagIndex('character', arg(args, 0))));

		/** `storyIsWeekIconReplaced(index)`. */
		addFunction(backend.SecStr.h('292e35282313290d3f3f3113393534083f2a363b393f3e'), function(args:Array<Dynamic>):Dynamic
			return replacementTag(tagIndex('character', arg(args, 0))).length > 0);

		/**
		 * `setMenuObjectCallback(tag, 'myFunc')`: makes a text/image added with
		 * `addMenuText`/`addMenuImage` clickable (works on the main menu and on
		 * scripted pages). An empty name removes the click again.
		 */
		addFunction(backend.SecStr.h('293f2e173f342f1538303f392e193b3636383b3931'), function(args:Array<Dynamic>):Dynamic {
			var tag:String = cleanMenuTag(aStr(args, 0));
			var spr:FlxSprite = menuSprite(tag);
			var host:Dynamic = scriptsHost();
			if (spr == null || host == null) return false;

			var func:String = aStr(args, 1).trim();
			if (func.length < 1) return host.removeScriptButton(tag);

			if (host.setScriptButtonCallback(tag, func)) return true;
			return host.addScriptButton(tag, spr, func);
		});

		// --- menu video (owned by the screen, not by a song) -----------------

		/**
		 * `startMenuVideo(path, {background, layer, audioOnly, loop, canSkip, play})`
		 * plays a video on the current menu screen (main menu, story, freeplay
		 * or a scripted page).
		 *
		 * - `background: true` draws the video *behind* the menu, so the
		 *   buttons, text and virtual pad stay on top of it
		 * - `layer: true` puts the video *inside* the menu: it covers the
		 *   background picture while the buttons, song rows, week rows, text
		 *   and the virtual pad keep drawing on top of it (the fourth video
		 *   mode, between the background and the UI)
		 * - `audioOnly: true` (alias `muteMusic`) silences the menu BGM while
		 *   the video's own audio track plays
		 * - `path` may be a key (`'intro'`), a file (`'intro.webm'`) or a full
		 *   path; every container listed in `Paths.videoExtensions` is tried
		 *
		 * Positional form also works:
		 * `startMenuVideo(path, background, audioOnly, loop, canSkip, play, layer)`.
		 */
		addFunction(backend.SecStr.h('292e3b282e173f342f0c333e3f35'), function(args:Array<Dynamic>):Dynamic {
			#if VIDEOS_ALLOWED
			var file:String = aStr(args, 0).trim();
			if (file.length < 1) return false;

			var options:Dynamic = arg(args, 1);
			// an options object, or positional booleans (the old style)
			var flags:Dynamic = (Std.isOfType(options, Bool) || Std.isOfType(options, String)) ? null : options;

			var background:Bool = flags == null ? aBool(args, 1) : optFlag(flags, 'background', false);
			var audioOnly:Bool = flags == null ? aBool(args, 2) : optFlag(flags, 'audioOnly', optFlag(flags, 'muteMusic', false));
			var loop:Bool = flags == null ? aBool(args, 3) : optFlag(flags, 'loop', false);
			var canSkip:Bool = flags == null ? aBool(args, 4, true) : optFlag(flags, 'canSkip', true);
			var play:Bool = flags == null ? aBool(args, 5, true) : optFlag(flags, 'play', true);
			var layer:Bool = flags == null ? aBool(args, 6) : optFlag(flags, 'layer', false);

			return playMenuVideo(file, canSkip, loop, play, background, audioOnly, layer);
			#else
			jsTrace('startMenuVideo: this build has no video support');
			return false;
			#end
		});

		addFunction(backend.SecStr.h('292e352a173f342f0c333e3f35'), function(args:Array<Dynamic>):Dynamic {
			#if VIDEOS_ALLOWED
			stopMenuVideo();
			#end
			return true;
		});

		addFunction(backend.SecStr.h('3329173f342f0c333e3f350a363b2333343d'), function(args:Array<Dynamic>):Dynamic {
			#if VIDEOS_ALLOWED
			return menuVideoPlaying();
			#else
			return false;
			#end
		});

		addFunction(backend.SecStr.h('3329173f342f0c333e3f35183b39313d28352f343e'), function(args:Array<Dynamic>):Dynamic {
			#if VIDEOS_ALLOWED
			return menuVideoBackground();
			#else
			return false;
			#end
		});

		/** `true` when the menu video sits between the background and the UI. */
		addFunction(backend.SecStr.h('3329173f342f0c333e3f35163b233f28'), function(args:Array<Dynamic>):Dynamic {
			#if VIDEOS_ALLOWED
			return menuVideoLayer();
			#else
			return false;
			#end
		});

		// --- pointer gestures: swipe / drag / tap / long press ---------------

		/**
		 * `setMenuObjectDraggable(tag, enabled, callback, minX, minY, maxX, maxY)`
		 * lets the player drag a menu element (built-in artwork or an image
		 * added by the script) with a finger or the mouse. The optional
		 * `callback(tag, x, y, dx, dy)` runs when the drag is released.
		 */
		addFunction(backend.SecStr.h('293f2e173f342f1538303f392e1e283b3d3d3b38363f'), function(args:Array<Dynamic>):Dynamic {
			var ui:MenuUI = menuUI();
			if (ui == null) return false;

			return ui.setDraggable(cleanMenuTag(aStr(args, 0)), aBool(args, 1, true), aStr(args, 2), optNum(args, 3),
				optNum(args, 4), optNum(args, 5), optNum(args, 6));
		});

		addFunction(backend.SecStr.h('3329173f342f1538303f392e1e283b3d3d3b38363f'), function(args:Array<Dynamic>):Dynamic {
			var ui:MenuUI = menuUI();
			return ui != null && ui.isDraggable(cleanMenuTag(aStr(args, 0)));
		});

		addFunction(backend.SecStr.h('3329173f342f1538303f392e1e283b3d3d33343d'), function(args:Array<Dynamic>):Dynamic {
			var ui:MenuUI = menuUI();
			return ui != null && ui.isDragging(cleanMenuTag(aStr(args, 0)));
		});

		/** Tag of the element the pointer is moving right now ('' when none). */
		addFunction(backend.SecStr.h('3d3f2e173f342f1e283b3d0e3b3d'), function(args:Array<Dynamic>):Dynamic {
			var ui:MenuUI = menuUI();
			return ui == null ? '' : ui.draggingTag();
		});

		/** Drops the current drag without waiting for the finger to lift. */
		addFunction(backend.SecStr.h('292e352a173f342f1e283b3d'), function(args:Array<Dynamic>):Dynamic {
			var ui:MenuUI = menuUI();
			if (ui == null) return false;

			ui.stopDrag();
			return true;
		});

		/**
		 * `setMenuGestureConfig(swipePx, dragPx, maxSwipeTime, longPressTime)`:
		 * tunes the thresholds (defaults 40px, 8px, 0.9s and 0.55s). Lower
		 * values make the gestures react sooner.
		 */
		addFunction(backend.SecStr.h('293f2e173f342f1d3f292e2f283f1935343c333d'), function(args:Array<Dynamic>):Dynamic {
			var g:backend.MenuGestures = menuGestures();
			if (g == null) return false;

			g.swipeThreshold = aNum(args, 0, g.swipeThreshold);
			g.dragThreshold = aNum(args, 1, g.dragThreshold);
			g.maxSwipeTime = aNum(args, 2, g.maxSwipeTime);
			g.longPressTime = aNum(args, 3, g.longPressTime);
			return true;
		});

		/**
		 * Everything the pointer did this frame: position, movement since the
		 * press (`totalDx`/`totalDy`), the per-frame flags (`justPressed`,
		 * `justReleased`, `tap`, `longPress`, `swiped`, ...) and the dragged
		 * element. `null` when the screen has no gesture layer.
		 */
		addFunction(backend.SecStr.h('3d3f2e173f342f1d3f292e2f283f'), function(args:Array<Dynamic>):Dynamic {
			var g:backend.MenuGestures = menuGestures();
			if (g == null) return null;

			var ui:MenuUI = menuUI();
			return {
				x: g.x,
				y: g.y,
				dx: g.dx,
				dy: g.dy,
				totalDx: g.totalDx,
				totalDy: g.totalDy,
				distance: g.distance,
				downTime: g.downTime,
				pressed: g.pressed,
				justPressed: g.justPressed,
				justReleased: g.justReleased,
				moved: g.moved,
				tap: g.tap,
				longPress: g.longPress,
				swiped: g.swiped,
				swipeDirection: g.swipeDirection,
				swipeDistance: g.swipeDistance,
				dragging: ui != null && ui.isAnyDragging(),
				dragTag: ui == null ? '' : ui.draggingTag()
			};
		});

		/** `'left'` / `'right'` / `'up'` / `'down'`, `''` when nothing was swiped. */
		addFunction(backend.SecStr.h('3d3f2e173f342f092d332a3f1e33283f392e333534'), function(args:Array<Dynamic>):Dynamic {
			var g:backend.MenuGestures = menuGestures();
			return g == null ? '' : g.swipeDirection;
		});

		/** `true` while a finger / mouse button is down on the screen. */
		addFunction(backend.SecStr.h('3329173f342f0a3533342e3f281e352d34'), function(args:Array<Dynamic>):Dynamic {
			var g:backend.MenuGestures = menuGestures();
			return g != null && g.pressed;
		});

		// --- scripted menu pages --------------------------------------------

		/** `pageOpen(name, ?bgImage)`: enters a page built by `onPageOpen`. */
		addFunction(backend.SecStr.h('2a3b3d3f152a3f34'), function(args:Array<Dynamic>):Dynamic {
			var name:String = aStr(args, 0).trim();
			if (name.length < 1) return false;

			return CustomMenuState.open(name, aStr(args, 1, ''));
		});

		/** Back to the previous page, or to the main menu. */
		addFunction(backend.SecStr.h('2a3b3d3f183b3931'), function(args:Array<Dynamic>):Dynamic
			return CustomMenuState.back());

		addFunction(backend.SecStr.h('2a3b3d3f1329152a3f34'), function(args:Array<Dynamic>):Dynamic
			return currentPage() != null);

		addFunction(backend.SecStr.h('3d3f2e0a3b3d3f143b373f'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page == null ? '' : page.getPageName();
		});

		addFunction(backend.SecStr.h('2a3b3d3f0e332e363f'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			if (page == null) return false;

			page.setTitle(aStr(args, 0), aInt(args, 1, 48));
			return true;
		});

		addFunction(backend.SecStr.h('2a3b3d3f093f2e181d'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			if (page == null) return false;

			page.setBackgroundImage(aStr(args, 0));
			return true;
		});

		addFunction(backend.SecStr.h('2a3b3d3f093f2e181d1e3337'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			if (page == null) return false;

			page.setBackgroundDim(aNum(args, 0, 0.45));
			return true;
		});

		/** `pageAddItem(id, text, size, color, font, x, y)`. */
		addFunction(backend.SecStr.h('2a3b3d3f1b3e3e132e3f37'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			if (page == null) return false;

			return page.addPageText(aStr(args, 0), aStr(args, 1), aInt(args, 2, 36), aStr(args, 3, 'FFFFFF'),
				aStr(args, 4, ''), optNum(args, 5), optNum(args, 6));
		});

		/** `pageAddImageItem(id, image, scale, prefix, x, y)`. */
		addFunction(backend.SecStr.h('2a3b3d3f1b3e3e13373b3d3f132e3f37'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			if (page == null) return false;

			return page.addPageImage(aStr(args, 0), aStr(args, 1), aNum(args, 2, 1), aStr(args, 3, ''), optNum(args, 4),
				optNum(args, 5));
		});

		addFunction(backend.SecStr.h('2a3b3d3f1b3e3e13373b3d3f132e3f371c2835371c33363f'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			if (page == null) return false;

			return page.addPageImageFromFile(aStr(args, 0), resolvePath(aStr(args, 1)), aNum(args, 2, 1), optNum(args, 3),
				optNum(args, 4));
		});

		addFunction(backend.SecStr.h('2a3b3d3f083f37352c3f132e3f37'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page != null && page.removePageItem(aStr(args, 0));
		});

		addFunction(backend.SecStr.h('2a3b3d3f19363f3b28132e3f3729'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			if (page == null) return false;

			page.clearPageItems();
			return true;
		});

		addFunction(backend.SecStr.h('2a3b3d3f163b23352f2e'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			if (page == null) return false;

			page.layoutItems(optNum(args, 0), optNum(args, 1));
			return true;
		});

		/** What a page entry does: state / page / callback / link. */
		addFunction(backend.SecStr.h('2a3b3d3f093f2e092e3b2e3f'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page != null && page.setItemState(aStr(args, 0), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('2a3b3d3f093f2e0a3b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page != null && page.setItemPage(aStr(args, 0), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('2a3b3d3f093f2e193b3636383b3931'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page != null && page.setItemCallback(aStr(args, 0), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('2a3b3d3f093f2e0f0816'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page != null && page.setItemURL(aStr(args, 0), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('2a3b3d3f093f2e0a3529'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page != null && page.setItemPos(aStr(args, 0), aNum(args, 1, 0), aNum(args, 2, 0));
		});

		addFunction(backend.SecStr.h('2a3b3d3f093f2e09393b363f'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page != null && page.setItemScale(aStr(args, 0), aNum(args, 1, 1), optNum(args, 2));
		});

		addFunction(backend.SecStr.h('2a3b3d3f093f2e1935363528'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page != null && page.setItemColor(aStr(args, 0), aStr(args, 1, 'FFFFFF'));
		});

		addFunction(backend.SecStr.h('2a3b3d3f093f2e0c33293338363f'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page != null && page.setItemVisible(aStr(args, 0), aBool(args, 1, true));
		});

		addFunction(backend.SecStr.h('2a3b3d3f093f2e1f343b38363f3e'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page != null && page.setItemEnabled(aStr(args, 0), aBool(args, 1, true));
		});

		addFunction(backend.SecStr.h('2a3b3d3f093f363f392e'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page != null && page.selectPageItem(arg(args, 0));
		});

		/** Runs an entry as if the player had clicked it. */
		addFunction(backend.SecStr.h('2a3b3d3f1b392e332c3b2e3f'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			if (page == null) return false;

			var value:Dynamic = arg(args, 0);
			var index:Int = -1;
			if (Std.isOfType(value, Int) || Std.isOfType(value, Float))
				index = Std.int(Std.parseFloat(Std.string(value)));
			else if (value != null)
				index = page.getPageItemIndex(Std.string(value));

			return index > -1 && page.activateItem(index);
		});

		addFunction(backend.SecStr.h('3d3f2e0a3b3d3f093f363f392e3f3e'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page == null ? -1 : page.getPageSelected();
		});

		addFunction(backend.SecStr.h('3d3f2e0a3b3d3f132e3f3719352f342e'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page == null ? 0 : page.getPageItemCount();
		});

		addFunction(backend.SecStr.h('3d3f2e0a3b3d3f132e3f37133e'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page == null ? '' : page.getPageItemId(aInt(args, 0, -1));
		});

		addFunction(backend.SecStr.h('3d3f2e0a3b3d3f132e3f3713343e3f22'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page == null ? -1 : page.getPageItemIndex(aStr(args, 0));
		});

		addFunction(backend.SecStr.h('2a3b3d3f16353931'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			if (page == null) return false;

			page.lockPage(aBool(args, 0, true));
			return true;
		});

		addFunction(backend.SecStr.h('3d3f2e0a3b3d3f163539313f3e'), function(args:Array<Dynamic>):Dynamic {
			var page:CustomMenuState = currentPage();
			return page != null && page.menuLocked;
		});

		// --- main menu entries that open a page -----------------------------

		/** `setMenuItemPage(indexOrId, 'extras')` (empty name clears). */
		addFunction(backend.SecStr.h('293f2e173f342f132e3f370a3b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			var option:String = menu.getMenuItemId(menuIndexArg(arg(args, 0)));
			return menu.setOptionPage(option, aStr(args, 1));
		});

		addFunction(backend.SecStr.h('293f2e173f342f152a2e3335340a3b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			return menu.setOptionPage(aStr(args, 0), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('293f2e173f342f09333e3f0a3b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			return menu.setOptionPage(sideOption(menu, arg(args, 0)), aStr(args, 1));
		});
		// --- the built-in menu items ----------------------------------------

		addFunction(backend.SecStr.h('3d3f2e173f342f132e3f3719352f342e'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			return menu == null ? 0 : menu.getMenuItemCount();
		});

		addFunction(backend.SecStr.h('293f2e173f342f132e3f370a3529'), function(args:Array<Dynamic>):Dynamic {
			var item:FlxSprite = mainMenuItem(menuIndexArg(arg(args, 0)));
			if (item == null) return false;

			item.x = aNum(args, 1, item.x);
			item.y = aNum(args, 2, item.y);
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f132e3f3709393b363f'), function(args:Array<Dynamic>):Dynamic {
			var item:FlxSprite = mainMenuItem(menuIndexArg(arg(args, 0)));
			if (item == null) return false;

			var scale:Float = aNum(args, 1, 1);
			item.scale.set(scale, scale);
			item.updateHitbox();
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f132e3f371b362a323b'), function(args:Array<Dynamic>):Dynamic {
			var item:FlxSprite = mainMenuItem(menuIndexArg(arg(args, 0)));
			if (item == null) return false;

			item.alpha = aNum(args, 1, 1);
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f132e3f370c33293338363f'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			// hiding an entry also moves the selection off it, so the empty
			// space it leaves behind is not clickable anymore
			return menu.setMenuItemVisibleAt(menuIndexArg(arg(args, 0)), aBool(args, 1, true));
		});

		addFunction(backend.SecStr.h('293f2e173f342f132e3f371f343b38363f3e'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			return menu.setMenuItemEnabledAt(menuIndexArg(arg(args, 0)), aBool(args, 1, true));
		});

		addFunction(backend.SecStr.h('3d3f2e173f342f132e3f371f343b38363f3e'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			return menu.getMenuItemEnabledAt(menuIndexArg(arg(args, 0)));
		});

		addFunction(backend.SecStr.h('3d3f2e173f342f132e3f370c33293338363f'), function(args:Array<Dynamic>):Dynamic {
			var item:FlxSprite = mainMenuItem(menuIndexArg(arg(args, 0)));
			return item != null && item.visible;
		});

		addFunction(backend.SecStr.h('293f2e173f342f132e3f371935363528'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			return menu.setMenuItemColorAt(menuIndexArg(arg(args, 0)), CoolUtil.colorFromString(aStr(args, 1, 'FFFFFF')));
		});

		addFunction(backend.SecStr.h('293f2e173f342f132e3f3713373b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var item:FlxSprite = mainMenuItem(menuIndexArg(arg(args, 0)));
			if (item == null) return false;

			return applyItemImage(item, aStr(args, 1), aStr(args, 2, ''));
		});

		// --- creating / removing entries ------------------------------------

		addFunction(backend.SecStr.h('3b3e3e173f342f132e3f37'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			var id:String = aStr(args, 0).trim();
			var image:String = aStr(args, 1).trim();
			if (id.length < 1 || image.length < 1) return false;

			var prefix:String = (arg(args, 4) == null) ? null : aStr(args, 4);
			var item:FlxSprite = menu.addMenuItem(id, image, prefix, optNum(args, 2), optNum(args, 3));
			if (item == null) return false;

			// optional 6th argument: the state it should open
			var stateName:String = aStr(args, 5);
			if (stateName.length > 0) menu.setOptionState(id, stateName);
			return true;
		});

		addFunction(backend.SecStr.h('3b3e3e173f342f132e3f371c2835371c33363f'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			var id:String = aStr(args, 0).trim();
			if (id.length < 1) return false;

			// One graphic per file instead of one per call: scripts rebuild the
			// menu on every screen change, and `FlxG.bitmap.add(bitmap)` used
			// to allocate a fresh cache entry (and a fresh GPU texture) each
			// time, so the cache grew with the amount of menu rebuilds.
			var path:String = resolvePath(aStr(args, 1));
			var cacheKey:String = 'jsmenuitem:' + path;
			var graphic:FlxGraphic = FlxG.bitmap.get(cacheKey);
			if (graphic == null)
			{
				var bitmap:BitmapData = readBitmapData(path);
				if (bitmap == null) return false;

				graphic = FlxGraphic.fromBitmapData(bitmap, false, cacheKey);
			}

			return menu.addMenuItemGraphic(id, graphic, optNum(args, 2), optNum(args, 3)) != null;
		});

		/** Text entry (bundled CJK font by default): `addMenuItemText(id, text, size, color, x, y, font)`. */
		addFunction(backend.SecStr.h('3b3e3e173f342f132e3f370e3f222e'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			var id:String = aStr(args, 0).trim();
			var text:String = aStr(args, 1);
			if (id.length < 1 || text.length < 1) return false;

			var size:Int = aInt(args, 2, 32);
			var label:FlxText = new FlxText(0, 0, 0, text, size);
			label.setFormat(menuFont(aStr(args, 6)), size, CoolUtil.colorFromString(aStr(args, 3, 'FFFFFF')),
				FlxTextAlign.CENTER, FlxTextBorderStyle.OUTLINE, FlxColor.BLACK);
			label.scrollFactor.set();
			label.antialiasing = ClientPrefs.data.antialiasing;

			return menu.addMenuItemSprite(id, label, optNum(args, 4), optNum(args, 5)) != null;
		});

		/**
		 * A clickable image that is *not* part of the selection list:
		 * `addMenuButton(tag, image, x, y, funcName, scale)`.
		 */
		addFunction(backend.SecStr.h('3b3e3e173f342f182f2e2e3534'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			var tag:String = cleanMenuTag(aStr(args, 0));
			var image:String = aStr(args, 1).trim();
			if (tag.length < 1 || image.length < 1) return false;

			var spr:FlxSprite = null;
			var graphic:FlxGraphic = null;
			try
			{
				graphic = Paths.image(image);
			}
			catch (e:Dynamic) {}

			if (graphic != null && graphic.bitmap != null)
			{
				spr = new FlxSprite(aNum(args, 2), aNum(args, 3), graphic);
			}
			else
			{
				var bitmap:BitmapData = readBitmapData(resolvePath(image));
				if (bitmap == null) return false;

				spr = new FlxSprite(aNum(args, 2), aNum(args, 3), bitmap);
			}

			spr.antialiasing = ClientPrefs.data.antialiasing;
			spr.scrollFactor.set();
			scaleMenuSprite(spr, aNum(args, 5, 1));

			dropMenuObject(tag);
			storeMenuObject(tag, spr);
			return menu.addScriptButton(tag, spr, aStr(args, 4));
		});

		addFunction(backend.SecStr.h('293f2e173f342f182f2e2e3534193b3636383b3931'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			return menu.setScriptButtonCallback(cleanMenuTag(aStr(args, 0)), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('283f37352c3f173f342f182f2e2e3534'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			var tag:String = cleanMenuTag(aStr(args, 0));
			if (menu != null) menu.removeScriptButton(tag);

			return dropMenuObject(tag);
		});

		addFunction(backend.SecStr.h('283f37352c3f173f342f132e3f37'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			return menu.removeMenuItemAt(menuIndexArg(arg(args, 0)));
		});

		addFunction(backend.SecStr.h('3d3f2e173f342f132e3f37133e'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return '';

			var id:String = menu.getMenuItemId(aInt(args, 0, -1));
			return id == null ? '' : id;
		});

		addFunction(backend.SecStr.h('3d3f2e173f342f132e3f3713343e3f22'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return -1;

			return menu.getMenuItemIndex(aStr(args, 0));
		});

		addFunction(backend.SecStr.h('3d3f2e173f342f132e3f3702'), function(args:Array<Dynamic>):Dynamic {
			var item:FlxSprite = mainMenuItem(menuIndexArg(arg(args, 0)));
			return item == null ? 0 : item.x;
		});

		addFunction(backend.SecStr.h('3d3f2e173f342f132e3f3703'), function(args:Array<Dynamic>):Dynamic {
			var item:FlxSprite = mainMenuItem(menuIndexArg(arg(args, 0)));
			return item == null ? 0 : item.y;
		});

		addFunction(backend.SecStr.h('3d3f2e173f342f132e3f370d333e2e32'), function(args:Array<Dynamic>):Dynamic {
			var item:FlxSprite = mainMenuItem(menuIndexArg(arg(args, 0)));
			return item == null ? 0 : item.width;
		});

		addFunction(backend.SecStr.h('3d3f2e173f342f132e3f37123f333d322e'), function(args:Array<Dynamic>):Dynamic {
			var item:FlxSprite = mainMenuItem(menuIndexArg(arg(args, 0)));
			return item == null ? 0 : item.height;
		});

		/** Re-layouts the center column: `menuLayout(startY, spacing)`. */
		addFunction(backend.SecStr.h('373f342f163b23352f2e'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			menu.layoutMenuItems(optNum(args, 0), aNum(args, 1, 140));
			return true;
		});

		// --- what happens when an entry is clicked --------------------------

		/** `setMenuItemState(indexOrId, 'FreeplayState')` (empty name clears). */
		addFunction(backend.SecStr.h('293f2e173f342f132e3f37092e3b2e3f'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			var option:String = menu.getMenuItemId(menuIndexArg(arg(args, 0)));
			return menu.setOptionState(option, aStr(args, 1));
		});

		/** `setMenuItemCallback(indexOrId, 'myFunc')` (empty name clears). */
		addFunction(backend.SecStr.h('293f2e173f342f193b373f283b00353537'), function(args:Array<Dynamic>):Dynamic {
			if (menuState() == null) return false;
			var z:Float = aNum(args, 0, 1);
			if (z < 0.1) z = 0.1;
			if (z > 4) z = 4;
			FlxG.camera.zoom = z;
			return z;
		});

		addFunction(backend.SecStr.h('293f2e173f342f193b373f283b1b343d363f'), function(args:Array<Dynamic>):Dynamic {
			if (menuState() == null) return false;
			FlxG.camera.angle = aNum(args, 0, 0);
			return FlxG.camera.angle;
		});

		addFunction(backend.SecStr.h('293f2e173f342f193b373f283b09323b313f'), function(args:Array<Dynamic>):Dynamic {
			if (menuState() == null) return false;
			FlxG.camera.shake(aNum(args, 0, 0.2), aNum(args, 1, 0.02));
			return true;
		});

		addFunction(backend.SecStr.h('283f293f2e173f342f193b373f283b'), function(args:Array<Dynamic>):Dynamic {
			if (menuState() == null) return false;
			FlxG.camera.zoom = 1;
			FlxG.camera.angle = 0;
			return true;
		});

		// ---------------------------------------------------------- loading screen
		addFunction(backend.SecStr.h('3b3e3e16353b3e33343d0e3f222e'), function(args:Array<Dynamic>):Dynamic {
			var st:Dynamic = FlxG.state;
			if (!Std.isOfType(st, states.LoadingState)) return '';
			return (cast st:states.LoadingState).addLoadingText(aStr(args, 0, ''), aNum(args, 1, 0), aNum(args, 2, 0), aInt(args, 3, 32), aInt(args, 4, 0xFFFFFFFF));
		});

		addFunction(backend.SecStr.h('3b3e3e16353b3e33343d13373b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var st:Dynamic = FlxG.state;
			if (!Std.isOfType(st, states.LoadingState)) return '';
			return (cast st:states.LoadingState).addLoadingImage(aStr(args, 0, ''), aNum(args, 1, 0), aNum(args, 2, 0), aNum(args, 3, 1));
		});

		addFunction(backend.SecStr.h('32333e3f16353b3e33343d1538303f392e'), function(args:Array<Dynamic>):Dynamic {
			var st:Dynamic = FlxG.state;
			if (!Std.isOfType(st, states.LoadingState)) return false;
			return (cast st:states.LoadingState).setLoadingVisible(aStr(args, 0, ''), false);
		});

		addFunction(backend.SecStr.h('2932352d16353b3e33343d1538303f392e'), function(args:Array<Dynamic>):Dynamic {
			var st:Dynamic = FlxG.state;
			if (!Std.isOfType(st, states.LoadingState)) return false;
			return (cast st:states.LoadingState).setLoadingVisible(aStr(args, 0, ''), true);
		});

		addFunction(backend.SecStr.h('37352c3f16353b3e33343d1538303f392e'), function(args:Array<Dynamic>):Dynamic {
			var st:Dynamic = FlxG.state;
			if (!Std.isOfType(st, states.LoadingState)) return false;
			return (cast st:states.LoadingState).moveLoadingObject(aStr(args, 0, ''), aNum(args, 1, 0), aNum(args, 2, 0));
		});

		addFunction(backend.SecStr.h('293f2e16353b3e33343d0e3f222e'), function(args:Array<Dynamic>):Dynamic {
			var st:Dynamic = FlxG.state;
			if (!Std.isOfType(st, states.LoadingState)) return false;
			return (cast st:states.LoadingState).setLoadingTextValue(aStr(args, 0, ''), aStr(args, 1, ''));
		});

		addFunction(backend.SecStr.h('293f2e16353b3e33343d183b39313d28352f343e1935363528'), function(args:Array<Dynamic>):Dynamic {
			var st:Dynamic = FlxG.state;
			if (!Std.isOfType(st, states.LoadingState)) return false;
			return (cast st:states.LoadingState).setLoadingBackgroundColor(aInt(args, 0, 0xFFFFFFFF));
		});

		// ------------------------------------------------------ extra strum strips
		addFunction(backend.SecStr.h('39283f3b2e3f1f222e283b092e282f371d28352f2a'), function(args:Array<Dynamic>):Dynamic {
			return backend.ExtraStrums.create(aStr(args, 0, ''), aStr(args, 1, ''), aNum(args, 2, 0), aNum(args, 3, 0), aStr(args, 4, 'game'));
		});

		addFunction(backend.SecStr.h('283f37352c3f1f222e283b092e282f371d28352f2a'), function(args:Array<Dynamic>):Dynamic {
			return backend.ExtraStrums.remove(aStr(args, 0, ''));
		});

		addFunction(backend.SecStr.h('39363f3b281f222e283b092e282f371d28352f2a29'), function(args:Array<Dynamic>):Dynamic {
			backend.ExtraStrums.clear();
			return true;
		});

		addFunction(backend.SecStr.h('293f2e1f222e283b092e282f370a3529'), function(args:Array<Dynamic>):Dynamic {
			var g = backend.ExtraStrums.find(aStr(args, 0, ''));
			if (g == null) return false;
			g.x = aNum(args, 1, g.x);
			g.y = aNum(args, 2, g.y);
			g.refresh();
			return true;
		});

		addFunction(backend.SecStr.h('293f2e1f222e283b092e282f3709393b363f'), function(args:Array<Dynamic>):Dynamic {
			var g = backend.ExtraStrums.find(aStr(args, 0, ''));
			if (g == null) return false;
			g.scale = aNum(args, 1, 1);
			g.refresh();
			return true;
		});

		addFunction(backend.SecStr.h('293f2e1f222e283b092e282f371b362a323b'), function(args:Array<Dynamic>):Dynamic {
			var g = backend.ExtraStrums.find(aStr(args, 0, ''));
			if (g == null) return false;
			g.alpha = aNum(args, 1, 1);
			g.refresh();
			return true;
		});

		addFunction(backend.SecStr.h('293f2e1f222e283b092e282f370c33293338363f'), function(args:Array<Dynamic>):Dynamic {
			var g = backend.ExtraStrums.find(aStr(args, 0, ''));
			if (g == null) return false;
			g.visible = aBool(args, 1);
			g.refresh();
			return true;
		});

		addFunction(backend.SecStr.h('293f2e1f222e283b092e282f37193b373f283b'), function(args:Array<Dynamic>):Dynamic {
			var g = backend.ExtraStrums.find(aStr(args, 0, ''));
			if (g == null) return false;
			g.cameraName = aStr(args, 1, 'game');
			g.refresh();
			return true;
		});

		addFunction(backend.SecStr.h('293f2e1f222e283b092e282f37102f3e3d3f'), function(args:Array<Dynamic>):Dynamic {
			var g = backend.ExtraStrums.find(aStr(args, 0, ''));
			if (g == null) return false;
			g.judge = aBool(args, 1);
			return g.judge;
		});

		addFunction(backend.SecStr.h('293f2e1f222e283b092e282f371b392e333534'), function(args:Array<Dynamic>):Dynamic {
			var g = backend.ExtraStrums.find(aStr(args, 0, ''));
			if (g == null) return false;
			var col:Int = aInt(args, 1, 0);
			if (col < 0 || col > 3) return false;
			g.actions[col] = aStr(args, 2, null);
			return true;
		});

		addFunction(backend.SecStr.h('293f2e1f222e283b092e282f371b392e332c3f'), function(args:Array<Dynamic>):Dynamic {
			var id:String = aStr(args, 0, '');
			backend.ExtraStrums.active = backend.ExtraStrums.find(id) == null ? null : id;
			return backend.ExtraStrums.active;
		});

		addFunction(backend.SecStr.h('292a3b2d341f222e283b14352e3f'), function(args:Array<Dynamic>):Dynamic {
			var g = backend.ExtraStrums.find(aStr(args, 0, ''));
			if (g == null) return false;
			return g.spawn(aNum(args, 2, 0), aInt(args, 1, 0)) != null;
		});

		addFunction(backend.SecStr.h('3d3f2e1f222e283b092e282f371d28352f2a29'), function(args:Array<Dynamic>):Dynamic {
			var list:Array<String> = [];
			for (g in backend.ExtraStrums.groups) if (g != null) list.push(g.id);
			return haxe.Json.stringify(list);
		});

		// Spawn a note straight into the normal lanes (no chart editor).
		addFunction(backend.SecStr.h('292a3b2d3414352e3f'), function(args:Array<Dynamic>):Dynamic {
			var play:states.PlayState = states.PlayState.instance;
			if (play == null) return false;
			var note = play.spawnNoteAt(aNum(args, 0, 0), aInt(args, 1, 0), aBool(args, 2, true), aNum(args, 3, 0), aStr(args, 4, ''));
			return note != null;
		});

		// ---- sound effects (DSP on the music / voices stream) ----
		addFunction(backend.SecStr.h('3b2a2a362309352f343e1c22'), function(args:Array<Dynamic>):Dynamic {
			var params:Map<String, Float> = new Map<String, Float>();
			var raw:Dynamic = args.length > 2 ? args[2] : null;

			if (raw != null && Reflect.isObject(raw))
			{
				for (key in Reflect.fields(raw))
					params.set(key, aNum([Reflect.field(raw, key)], 0, 1));
			}

			return backend.audio.SoundFx.apply(aStr(args, 0, ''), aStr(args, 1, ''), params);
		});
		addFunction(backend.SecStr.h('39363f3b2809352f343e1c22'), function(args:Array<Dynamic>):Dynamic {
			return backend.audio.SoundFx.clear(aStr(args, 0, ''));
		});
		addFunction(backend.SecStr.h('293f2e09352f343e1c220a3b283b37'), function(args:Array<Dynamic>):Dynamic {
			return backend.audio.SoundFx.setParam(aStr(args, 0, ''), aStr(args, 1, ''), aStr(args, 2, ''), aNum(args, 3, 0));
		});
		addFunction(backend.SecStr.h('3633292e09352f343e1c22'), function(args:Array<Dynamic>):Dynamic {
			return backend.audio.SoundFx.list(aStr(args, 0, ''));
		});
		addFunction(backend.SecStr.h('29352f343e1c221b2c3b33363b38363f'), function(args:Array<Dynamic>):Dynamic {
			return backend.audio.SoundFx.available();
		});

		// ---- GIF sprites: work in gameplay, menus and scripted pages ----
		addFunction(backend.SecStr.h('373b313f1d333c'), function(args:Array<Dynamic>):Dynamic {
			return GifFunctions.make(aStr(args, 0, ''), aStr(args, 1, ''), aNum(args, 2, 0), aNum(args, 3, 0), aStr(args, 4, 'game'));
		});
		addFunction(backend.SecStr.h('283f37352c3f1d333c'), function(args:Array<Dynamic>):Dynamic {
			return GifFunctions.remove(aStr(args, 0, ''));
		});
		addFunction(backend.SecStr.h('2a363b231d333c'), function(args:Array<Dynamic>):Dynamic {
			return GifFunctions.setPlaying(aStr(args, 0, ''), true);
		});
		addFunction(backend.SecStr.h('2a3b2f293f1d333c'), function(args:Array<Dynamic>):Dynamic {
			return GifFunctions.setPlaying(aStr(args, 0, ''), false);
		});
		addFunction(backend.SecStr.h('292e352a1d333c'), function(args:Array<Dynamic>):Dynamic {
			var gif = GifFunctions.get(aStr(args, 0, ''));
			if (gif == null) return false;
			gif.stop();
			return true;
		});
		addFunction(backend.SecStr.h('293f2e1d333c092a3f3f3e'), function(args:Array<Dynamic>):Dynamic {
			var gif = GifFunctions.get(aStr(args, 0, ''));
			if (gif == null) return false;
			gif.setSpeed(aNum(args, 1, 1));
			return true;
		});
		addFunction(backend.SecStr.h('293f2e1d333c1635352a'), function(args:Array<Dynamic>):Dynamic {
			var gif = GifFunctions.get(aStr(args, 0, ''));
			if (gif == null) return false;
			gif.setLoop(aInt(args, 1, 0));
			return true;
		});
		addFunction(backend.SecStr.h('293f2e1d333c1c283b373f'), function(args:Array<Dynamic>):Dynamic {
			var gif = GifFunctions.get(aStr(args, 0, ''));
			if (gif == null) return false;
			gif.gotoFrame(aInt(args, 1, 0));
			return true;
		});
		addFunction(backend.SecStr.h('3d3f2e1d333c1c283b373f'), function(args:Array<Dynamic>):Dynamic {
			var gif = GifFunctions.get(aStr(args, 0, ''));
			return gif == null ? -1 : gif.frameIndex;
		});
		addFunction(backend.SecStr.h('3d3f2e1d333c1c283b373f19352f342e'), function(args:Array<Dynamic>):Dynamic {
			var gif = GifFunctions.get(aStr(args, 0, ''));
			return gif == null ? -1 : gif.getFrameCount();
		});

		// Extra strip helpers: spacing / skin / follow / queries.
		addFunction(backend.SecStr.h('293f2e1f222e283b092e282f37092a3b3933343d'), function(args:Array<Dynamic>):Dynamic {
			var g = backend.ExtraStrums.find(aStr(args, 0, ''));
			if (g == null) return false;
			g.spacing = aNum(args, 1, 1);
			if (g.spacing < 0.05) g.spacing = 0.05;
			g.refresh();
			return true;
		});

		addFunction(backend.SecStr.h('293f2e1f222e283b092e282f3709313334'), function(args:Array<Dynamic>):Dynamic {
			var g = backend.ExtraStrums.find(aStr(args, 0, ''));
			if (g == null) return false;
			g.skin = aStr(args, 1, '');
			for (s in g.strums) if (s != null && g.skin.length > 0) s.texture = g.skin;
			for (n in g.notes.members) if (n != null && g.skin.length > 0) n.texture = g.skin;
			g.captureBaseScales(); // new skin = new base scale
			g.refresh();
			return true;
		});

		addFunction(backend.SecStr.h('293f2e1f222e283b092e282f371c353636352d'), function(args:Array<Dynamic>):Dynamic {
			var g = backend.ExtraStrums.find(aStr(args, 0, ''));
			if (g == null) return false;

			var tag:String = aStr(args, 1, '');
			if (tag.length < 1)
			{
				g.follow = null;
				return true;
			}

			var obj:Dynamic = resolveObject(tag);
			if (obj == null || !Std.isOfType(obj, flixel.FlxObject)) return false;

			var target:flixel.FlxObject = cast obj;
			g.follow = target;
			g.followOffX = aNum(args, 2, 0) - target.x;
			g.followOffY = aNum(args, 3, 0) - target.y;
			return true;
		});

		addFunction(backend.SecStr.h('3d3f2e1f222e283b092e282f371b392e332c3f'), function(args:Array<Dynamic>):Dynamic {
			return backend.ExtraStrums.active;
		});

		addFunction(backend.SecStr.h('323b291f222e283b092e282f37'), function(args:Array<Dynamic>):Dynamic {
			return backend.ExtraStrums.find(aStr(args, 0, '')) != null;
		});

		addFunction(backend.SecStr.h('3d3f2e1f222e283b092e282f370a3529'), function(args:Array<Dynamic>):Dynamic {
			var g = backend.ExtraStrums.find(aStr(args, 0, ''));
			if (g == null) return 'null';
			return haxe.Json.stringify({x: g.x, y: g.y, scale: g.scale, alpha: g.alpha, camera: g.cameraName, judge: g.judge});
		});

		addFunction(backend.SecStr.h('293f2e173f342f132e3f37193b3636383b3931'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			var option:String = menu.getMenuItemId(menuIndexArg(arg(args, 0)));
			return menu.setOptionCallback(option, aStr(args, 1));
		});

		addFunction(backend.SecStr.h('293f2e173f342f152a2e333534092e3b2e3f'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			return menu.setOptionState(aStr(args, 0), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('293f2e173f342f152a2e333534193b3636383b3931'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			return menu.setOptionCallback(aStr(args, 0), aStr(args, 1));
		});

		/** Jumps to a state by name: 'FreeplayState', 'options', 'Credits', ... */
		addFunction(backend.SecStr.h('352a3f34173f342f092e3b2e3f'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (!MainMenuState.switchToMenuState(aStr(args, 0))) return false;

			if (menu != null) menu.markMenuLeft();
			return true;
		});

		addFunction(backend.SecStr.h('3f22332e0e350e332e363f'), function(args:Array<Dynamic>):Dynamic
			return MenuNav.toState(new TitleState()));

		addFunction(backend.SecStr.h('373f342f083f292e3b282e'), function(args:Array<Dynamic>):Dynamic {
			CustomMenuState.clearPageStack();
			return MenuNav.toMenu();
		});

		addFunction(backend.SecStr.h('373f342f152a3f340f0816'), function(args:Array<Dynamic>):Dynamic
			return MenuNav.toURL(aStr(args, 0)));


		// --- selection / input ------------------------------------------------

		addFunction(backend.SecStr.h('373f342f093f363f392e'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			return menu.selectMenuItem(menuIndexArg(arg(args, 0)));
		});

		addFunction(backend.SecStr.h('3d3f2e173f342f093f363f392e3f3e'), function(args:Array<Dynamic>):Dynamic {
			// the same call works on every menu screen
			var story:StoryMenuState = currentStory();
			if (story != null) return story.getSelectedWeekIndex();

			var freeplay:FreeplayState = currentFreeplay();
			if (freeplay != null) return freeplay.getSelectedIndex();

			return MainMenuState.curSelected;
		});

		addFunction(backend.SecStr.h('3d3f2e173f342f1935362f3734'), function(args:Array<Dynamic>):Dynamic
			return MainMenuState.columnName(MainMenuState.curColumn));

		addFunction(backend.SecStr.h('293f2e173f342f1935362f3734'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			return menu.setColumnByName(aStr(args, 0));
		});

		/** Freezes the whole menu (nothing is selected or clicked while locked). */
		addFunction(backend.SecStr.h('373f342f16353931'), function(args:Array<Dynamic>):Dynamic {
			var host:Dynamic = scriptsHost();
			if (host == null) return false;

			host.menuLocked = true;
			return true;
		});

		/** Un-freezes the menu and undoes a confirm (flicker/fade). */
		addFunction(backend.SecStr.h('373f342f0f3436353931'), function(args:Array<Dynamic>):Dynamic {
			var host:Dynamic = scriptsHost();
			if (host == null) return false;

			host.menuLocked = false;

			// only the main menu fades its entries on confirm
			var menu:MainMenuState = currentMainMenu();
			if (menu != null) menu.unlockMenu();
			return true;
		});

		addFunction(backend.SecStr.h('3d3f2e173f342f163539313f3e'), function(args:Array<Dynamic>):Dynamic {
			var host:Dynamic = scriptsHost();
			return host != null && host.menuLocked;
		});

		addFunction(backend.SecStr.h('283f3c283f2932173f342f'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			menu.refreshMenu();
			return true;
		});

		addFunction(backend.SecStr.h('373f342f0a363b2309352f343e'), function(args:Array<Dynamic>):Dynamic {
			FlxG.sound.play(Paths.sound(aStr(args, 0, 'scrollMenu')));
			return true;
		});

		// --- the left/right entries -------------------------------------------

		addFunction(backend.SecStr.h('293f2e173f342f09333e3f0c33293338363f'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			var item:FlxSprite = menu.sideItem(menuColumnArg(arg(args, 0)));
			if (item == null) return false;

			item.visible = aBool(args, 1, true);
			if (!item.visible && !menu.isSideItemUsable(MainMenuState.curColumn))
				MainMenuState.curColumn = MainMenuColumn.CENTER;

			menu.refreshMenu();
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f09333e3f0a3529'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			var item:FlxSprite = menu.sideItem(menuColumnArg(arg(args, 0)));
			if (item == null) return false;

			item.x = aNum(args, 1, item.x);
			item.y = aNum(args, 2, item.y);
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f09333e3f1935363528'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			var item:FlxSprite = menu.sideItem(menuColumnArg(arg(args, 0)));
			if (item == null) return false;

			item.color = CoolUtil.colorFromString(aStr(args, 1, 'FFFFFF'));
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f09333e3f13373b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			var item:FlxSprite = menu.sideItem(menuColumnArg(arg(args, 0)));
			if (item == null) return false;

			return applyItemImage(item, aStr(args, 1), aStr(args, 2, ''));
		});

		addFunction(backend.SecStr.h('293f2e173f342f09333e3f092e3b2e3f'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			return menu.setOptionState(sideOption(menu, arg(args, 0)), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('293f2e173f342f09333e3f193b3636383b3931'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			return menu.setOptionCallback(sideOption(menu, arg(args, 0)), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('3d3f2e173f342f09333e3f152a2e333534'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return '';

			var option:String = sideOption(menu, arg(args, 0));
			return option == null ? '' : option;
		});

		// --- background ------------------------------------------------------

		addFunction(backend.SecStr.h('293f2e173f342f181d'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null) return false;

			menu.setBackgroundImage(aStr(args, 0));
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f181d1935363528'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null || menu.bg == null) return false;

			menu.bg.color = CoolUtil.colorFromString(aStr(args, 0, 'FFFFFF'));
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f181d0c33293338363f'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null || menu.bg == null) return false;

			menu.bg.visible = aBool(args, 0, true);
			return true;
		});

		addFunction(backend.SecStr.h('293f2e173f342f173b3d3f342e3b1b362a323b'), function(args:Array<Dynamic>):Dynamic {
			var menu:MainMenuState = currentMainMenu();
			if (menu == null || menu.magenta == null) return false;

			var alpha:Float = aNum(args, 0, 1);
			menu.magenta.alpha = alpha;
			menu.magenta.visible = alpha > 0;
			return true;
		});

		// --- song / week lists (any script, also during a song) -------------

		/**
		 * `getAllSongs()`: JSON array with every song of every loaded week.
		 * Entry: {song, week, weekIndex, weekName, background, character,
		 *         color, difficulties, unlocked}
		 * Use `JSON.parse(getAllSongs())` to get a real array.
		 */
		addFunction(backend.SecStr.h('3d3f2e1b36360935343d29'), function(args:Array<Dynamic>):Dynamic
			return backend.SongList.toJson(backend.SongList.allSongs()));

		/** `getAllSongNames()`: JSON array of song names only. */
		addFunction(backend.SecStr.h('3d3f2e1b36360935343d143b373f29'), function(args:Array<Dynamic>):Dynamic {
			var names:Array<String> = [];
			for (song in backend.SongList.allSongs()) names.push(song.song);
			return backend.SongList.toJson(names);
		});

		/** `getAllWeeks()`: JSON array of week objects (incl. `songs`). */
		addFunction(backend.SecStr.h('3d3f2e1b36360d3f3f3129'), function(args:Array<Dynamic>):Dynamic
			return backend.SongList.toJson(backend.SongList.allWeeks()));

		addFunction(backend.SecStr.h('3d3f2e0935343d19352f342e'), function(args:Array<Dynamic>):Dynamic
			return backend.SongList.songCount());

		addFunction(backend.SecStr.h('3d3f2e0935343d143b373f'), function(args:Array<Dynamic>):Dynamic {
			var songs:Array<Dynamic> = backend.SongList.allSongs();
			var index:Int = aInt(args, 0, -1);
			return (index < 0 || index >= songs.length) ? '' : songs[index].song;
		});

		addFunction(backend.SecStr.h('3d3f2e0935343d0d3f3f31'), function(args:Array<Dynamic>):Dynamic {
			var songs:Array<Dynamic> = backend.SongList.allSongs();
			var index:Int = aInt(args, 0, -1);
			return (index < 0 || index >= songs.length) ? '' : songs[index].week;
		});

		/** `getWeekCount()`: how many weeks are loaded (story + freeplay). */
		addFunction(backend.SecStr.h('3d3f2e0d3f3f3119352f342e'), function(args:Array<Dynamic>):Dynamic
			return backend.SongList.weekCount());

		addFunction(backend.SecStr.h('3d3f2e0d3f3f31133e'), function(args:Array<Dynamic>):Dynamic
			return backend.SongList.weekIdAt(aInt(args, 0, -1)));

		/** `getWeekSongs(week)`: JSON array of the week's song names. */
		addFunction(backend.SecStr.h('3d3f2e0d3f3f310935343d29'), function(args:Array<Dynamic>):Dynamic {
			var id:String = weekArg(arg(args, 0));
			if (id.length < 1) return '[]';

			var names:Array<String> = [];
			for (song in backend.SongList.songsOfWeek(id)) names.push(song.song);
			return backend.SongList.toJson(names);
		});

		addFunction(backend.SecStr.h('33290d3f3f310f34363539313f3e'), function(args:Array<Dynamic>):Dynamic {
			var id:String = weekArg(arg(args, 0));
			return id.length > 0 && backend.SongList.isUnlocked(WeekData.weeksLoaded.get(id));
		});

		/** Difficulties of the week a song belongs to (`JSON` array). */
		addFunction(backend.SecStr.h('3d3f2e0935343d1e333c3c33392f362e333f29'), function(args:Array<Dynamic>):Dynamic {
			var song:Dynamic = songArg(arg(args, 0));
			return song == null ? '[]' : backend.SongList.toJson(song.difficulties);
		});

		addFunction(backend.SecStr.h('3d3f2e1e333c3c33392f362e231633292e'), function(args:Array<Dynamic>):Dynamic {
			var list:Array<String> = (Difficulty.list != null && Difficulty.list.length > 0) ? Difficulty.list : Difficulty.defaultList;
			return backend.SongList.toJson(list);
		});

		addFunction(backend.SecStr.h('3d3f2e1e333c3c33392f362e2319352f342e'), function(args:Array<Dynamic>):Dynamic
			return (Difficulty.list == null) ? 0 : Difficulty.list.length);

		addFunction(backend.SecStr.h('3d3f2e1e333c3c33392f362e23143b373f'), function(args:Array<Dynamic>):Dynamic {
			if (Difficulty.list == null) return '';
			var index:Int = aInt(args, 0, -1);
			return (index < 0 || index >= Difficulty.list.length) ? '' : Difficulty.list[index];
		});

		// --- week visibility (hide the vanilla weeks for total conversions) ---

		addFunction(backend.SecStr.h('32333e3f0c3b343336363b0d3f3f3129'), function(args:Array<Dynamic>):Dynamic {
			backend.WeekData.hideVanillaWeeks = true;
			backend.WeekData.applyWeekVisibility();
			return true;
		});

		addFunction(backend.SecStr.h('2932352d0c3b343336363b0d3f3f3129'), function(args:Array<Dynamic>):Dynamic {
			backend.WeekData.hideVanillaWeeks = false;
			backend.WeekData.applyWeekVisibility();
			return true;
		});

		addFunction(backend.SecStr.h('293f2e0c3b343336363b0d3f3f312912333e3e3f34'), function(args:Array<Dynamic>):Dynamic {
			backend.WeekData.hideVanillaWeeks = aBool(args, 0, true);
			backend.WeekData.applyWeekVisibility();
			return true;
		});

		addFunction(backend.SecStr.h('33290c3b343336363b0d3f3f312912333e3e3f34'), function(args:Array<Dynamic>):Dynamic {
			return backend.WeekData.hideVanillaWeeks;
		});

		addFunction(backend.SecStr.h('32333e3f0d3f3f31'), function(args:Array<Dynamic>):Dynamic {
			backend.WeekData.setWeekHidden(aStr(args, 0), true);
			backend.WeekData.applyWeekVisibility();
			return true;
		});

		addFunction(backend.SecStr.h('2932352d0d3f3f31'), function(args:Array<Dynamic>):Dynamic {
			backend.WeekData.setWeekHidden(aStr(args, 0), false);
			backend.WeekData.applyWeekVisibility();
			return true;
		});

		addFunction(backend.SecStr.h('33290d3f3f3112333e3e3f34'), function(args:Array<Dynamic>):Dynamic {
			return backend.WeekData.isWeekNameHidden(aStr(args, 0));
		});

		addFunction(backend.SecStr.h('3d3f2e12333e3e3f340d3f3f3129'), function(args:Array<Dynamic>):Dynamic {
			return haxe.Json.stringify(backend.WeekData.hiddenWeekNames());
		});

		addFunction(backend.SecStr.h('39363f3b2812333e3e3f340d3f3f3129'), function(args:Array<Dynamic>):Dynamic {
			backend.WeekData.clearWeekHiding();
			backend.WeekData.applyWeekVisibility();
			return true;
		});

		addFunction(backend.SecStr.h('283f3c283f29320d3f3f3129'), function(args:Array<Dynamic>):Dynamic {
			backend.WeekData.applyWeekVisibility();
			return true;
		});

		// --- story mode screen ----------------------------------------------

		addFunction(backend.SecStr.h('292e3528231d3f2e0d3f3f3119352f342e'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			return story == null ? 0 : story.getWeekCount();
		});

		addFunction(backend.SecStr.h('292e3528231d3f2e0d3f3f31133e'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			return story == null ? '' : story.getWeekIdAt(aInt(args, 0, -1));
		});

		addFunction(backend.SecStr.h('292e3528231d3f2e0d3f3f31143b373f'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			return story == null ? '' : story.getWeekNameAt(aInt(args, 0, -1));
		});

		/** `storyGetWeekSongs(index)` / `(weekId)`: JSON array of song names. */
		addFunction(backend.SecStr.h('292e3528231d3f2e0d3f3f310935343d29'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			if (story == null) return '[]';

			var index:Int = story.resolveWeekIndex(arg(args, 0));
			return backend.SongList.toJson(story.getWeekSongsAt(index));
		});

		addFunction(backend.SecStr.h('292e35282313290d3f3f31163539313f3e'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			if (story == null) return true;
			return story.isWeekLockedAt(story.resolveWeekIndex(arg(args, 0)));
		});

		addFunction(backend.SecStr.h('292e3528231d3f2e093f363f392e3f3e0d3f3f31'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			return story == null ? -1 : story.getSelectedWeekIndex();
		});

		addFunction(backend.SecStr.h('292e3528231d3f2e093f363f392e3f3e0d3f3f31133e'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			return story == null ? '' : story.getSelectedWeekId();
		});

		/** `storySelectWeek(indexOrId)`: highlights a week (no song start). */
		addFunction(backend.SecStr.h('292e352823093f363f392e0d3f3f31'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			if (story == null) return false;

			return story.selectWeekByIndex(story.resolveWeekIndex(arg(args, 0)));
		});

		/** Same as pressing ACCEPT on the highlighted week. */
		addFunction(backend.SecStr.h('292e3528231935343c3328370d3f3f31'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			return story != null && story.confirmWeek();
		});

		addFunction(backend.SecStr.h('292e3528231d3f2e1e333c3c33392f362e23'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			return story == null ? -1 : story.getDifficultyIndex();
		});

		addFunction(backend.SecStr.h('292e3528231d3f2e1e333c3c33392f362e23143b373f'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			return story == null ? '' : story.getDifficultyName();
		});

		/** `storySetWeekPage(indexOrId, 'extras')` ('' clears it). */
		addFunction(backend.SecStr.h('292e352823093f2e0d3f3f310a3b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			return story != null && story.setWeekAction('page', arg(args, 0), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('292e352823093f2e0d3f3f31092e3b2e3f'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			return story != null && story.setWeekAction('state', arg(args, 0), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('292e352823093f2e0d3f3f31193b3636383b3931'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			return story != null && story.setWeekAction('callback', arg(args, 0), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('292e352823093f2e0d3f3f310f0816'), function(args:Array<Dynamic>):Dynamic {
			var story:StoryMenuState = currentStory();
			return story != null && story.setWeekAction('url', arg(args, 0), aStr(args, 1));
		});

		// --- freeplay screen ------------------------------------------------

		addFunction(backend.SecStr.h('3c283f3f2a363b231d3f2e0935343d19352f342e'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay == null ? 0 : freeplay.getSongCount();
		});

		addFunction(backend.SecStr.h('3c283f3f2a363b231d3f2e0935343d143b373f'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay == null ? '' : freeplay.getSongNameAt(aInt(args, 0, -1));
		});

		addFunction(backend.SecStr.h('3c283f3f2a363b231d3f2e0935343d19323b283b392e3f28'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay == null ? '' : freeplay.getSongCharacterAt(aInt(args, 0, -1));
		});

		/** Colour of the entry as `0xRRGGBB` (for `setProperty(..., 'color')`). */
		addFunction(backend.SecStr.h('3c283f3f2a363b231d3f2e0935343d1935363528'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay == null ? 0xFFFFFFFF : freeplay.getSongColorAt(aInt(args, 0, -1));
		});

		addFunction(backend.SecStr.h('3c283f3f2a363b231d3f2e093f363f392e3f3e'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay == null ? -1 : freeplay.getSelectedIndex();
		});

		addFunction(backend.SecStr.h('3c283f3f2a363b231d3f2e093f363f392e3f3e0935343d'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay == null ? '' : freeplay.getSelectedSong();
		});

		/** `freeplaySelectSong(indexOrName)`: highlights a song. */
		addFunction(backend.SecStr.h('3c283f3f2a363b23093f363f392e0935343d'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			if (freeplay == null) return false;

			return freeplay.selectSongByIndex(freeplay.resolveSongIndex(arg(args, 0)));
		});

		/** `freeplayPlaySong(?indexOrName)`: starts the song right away. */
		addFunction(backend.SecStr.h('3c283f3f2a363b230a363b230935343d'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			if (freeplay == null) return false;

			if (arg(args, 0) != null)
			{
				var index:Int = freeplay.resolveSongIndex(arg(args, 0));
				if (index < 0 || !freeplay.selectSongByIndex(index)) return false;
			}
			return freeplay.playSong();
		});

		/** Same as pressing ACCEPT on the highlighted song. */
		addFunction(backend.SecStr.h('3c283f3f2a363b231935343c3328370935343d'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay != null && freeplay.confirmSong();
		});

		addFunction(backend.SecStr.h('3c283f3f2a363b2313290a363b2333343d0a283f2c333f2d'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay != null && freeplay.isPreviewPlaying();
		});

		addFunction(backend.SecStr.h('3c283f3f2a363b231d3f2e1e333c3c33392f362e23'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay == null ? -1 : freeplay.getDifficultyIndex();
		});

		addFunction(backend.SecStr.h('3c283f3f2a363b231d3f2e1e333c3c33392f362e23143b373f'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay == null ? '' : freeplay.getDifficultyNameAt();
		});

		/** `freeplaySetDifficulty(2)` or `freeplaySetDifficulty('Hard')`. */
		addFunction(backend.SecStr.h('3c283f3f2a363b23093f2e1e333c3c33392f362e23'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay != null && freeplay.setDifficultyValue(arg(args, 0));
		});

		/** `freeplaySetSongPage(indexOrName, 'extras')` ('' clears it). */
		addFunction(backend.SecStr.h('3c283f3f2a363b23093f2e0935343d0a3b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay != null && freeplay.setSongAction('page', arg(args, 0), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('3c283f3f2a363b23093f2e0935343d092e3b2e3f'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay != null && freeplay.setSongAction('state', arg(args, 0), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('3c283f3f2a363b23093f2e0935343d193b3636383b3931'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay != null && freeplay.setSongAction('callback', arg(args, 0), aStr(args, 1));
		});

		addFunction(backend.SecStr.h('3c283f3f2a363b23093f2e0935343d0f0816'), function(args:Array<Dynamic>):Dynamic {
			var freeplay:FreeplayState = currentFreeplay();
			return freeplay != null && freeplay.setSongAction('url', arg(args, 0), aStr(args, 1));
		});

		/**
		 * `freeplaySetTouchMode('touch' | 'keys')`: how taps on the song list
		 * behave. `'touch'` = first tap selects, second tap starts the song;
		 * `'keys'` = the list ignores taps, only the virtual pad works.
		 * Kept in a static, so a main menu script can set it too.
		 */
		addFunction(backend.SecStr.h('3c283f3f2a363b23093f2e0e352f393217353e3f'), function(args:Array<Dynamic>):Dynamic {
			return FreeplayState.setTouchMode(aStr(args, 0));
		});

		addFunction(backend.SecStr.h('3c283f3f2a363b231d3f2e0e352f393217353e3f'), function(args:Array<Dynamic>):Dynamic {
			return FreeplayState.getTouchMode();
		});
	}

	// --- custom substates & shaders ------------------------------------------

	#if (!flash && sys)
	public var runtimeShaders:Map<String, Array<String>> = new Map<String, Array<String>>();
	#end

	#if (!flash && sys)
	/**
	 * Camera behind `name`: `"camGame"` / `"camHUD"` / `"camOther"`, the short
	 * spellings, or **any** camera a mod registered as a state variable
	 * (`"camAlt"`, ...).
	 *
	 * `null` means "this is not a camera", which lets every caller fall back to
	 * the sprite path. Same lookup rules as the Lua API (`ShaderFunctions`), so
	 * `setSpriteShader('camHUD', ...)` keeps working from both sides.
	 */
	/**
	 * `camGame` / `camHUD` / `camOther` (+ shorthand), or a camera exposed on the
	 * current state. Kept here (instead of `ShaderFunctions`, which is Lua-only) so
	 * the JS backend can shade cameras on builds without Lua.
	 */
	static function resolveBuiltinCamera(name:String):FlxCamera
	{
		if (name == null || name.length < 1) return null;

		var lower:String = name.toLowerCase();
		var ps = states.PlayState.instance;

		if (lower == 'camgame' || lower == 'game') return FlxG.camera;
		if (lower == 'camhud' || lower == 'hud') return ps != null ? ps.camHUD : null;
		if (lower == 'camother' || lower == 'other') return ps != null ? ps.camOther : null;

		var raw:Dynamic = null;
		try raw = Reflect.field(FlxG.state, name) catch (e:Dynamic) {}
		if (Std.isOfType(raw, FlxCamera)) return cast raw;

		try raw = MusicBeatState.getVariables().get(name) catch (e:Dynamic) {}
		return Std.isOfType(raw, FlxCamera) ? cast raw : null;
	}

	static function cameraOfPath(name:String):FlxCamera
	{
		var camera:FlxCamera = resolveBuiltinCamera(name);
		if (camera != null) return camera;

		// "game.camHUD"-style paths, or a camera a script exposed elsewhere
		if (name != null && name.indexOf('.') > -1)
		{
			var value:Dynamic = resolveObjectPath(name);
			if (Std.isOfType(value, FlxCamera)) return cast value;
		}

		return null;
	}

	/**
	 * Shader currently used by `obj` - sprite/group **or** camera (built-in and
	 * custom). Used by all the `setShader*` / `getShader*` functions below, so a
	 * camera tint can be animated exactly like a sprite tint.
	 */
	static function getShader(obj:String):flixel.addons.display.FlxRuntimeShader
	{
		var camera:FlxCamera = cameraOfPath(obj);
		if (camera != null) return render.ModRender.cameraShader(camera);

		var targets:Array<FlxSprite> = spritesOf(resolveObjectPath(obj));
		if (targets.length < 1) return null;

		var shader = targets[0].shader;
		if (!Std.isOfType(shader, flixel.addons.display.FlxRuntimeShader)) return null;
		return cast shader;
	}

	/**
	 * `setCameraShader` for cameras: attaches `shaderName` to `camera.filters`.
	 * Everything the camera draws (characters, notes, HUD, ...) is affected, and
	 * the uniforms can then be animated with `setShaderFloat('camHUD', ...)`.
	 */
	function applyCameraShader(camera:FlxCamera, shaderName:String, who:String):Bool
	{
		if (camera == null)
		{
			jsTrace(who + ': camera not found!');
			return false;
		}

		if (!ClientPrefs.data.shaders)
		{
			jsTrace(who + ': runtime shaders are turned off in the options');
			return false;
		}

		if (render.ModRender.attachCamera(camera, shaderName) != null)
		{
			jsTrace(who + ': "' + shaderName + '" applied to ' + render.ModRender.cameraName(camera));
			return true;
		}

		var reason:String = render.ModRender.lastError;
		jsTrace(who + ': ' + ((reason == null || reason.length < 1) ? 'shader "' + shaderName + '" could not be applied' : reason));
		return false;
	}

	/**
	 * Applies `shaderName` to every sprite in `targets`, the JS counterpart of
	 * `ShaderFunctions.setSpriteShader` / `setSpriteShaderShared`.
	 *
	 * `ModRender` is asked first, so `mods/render/*.frag` works exactly like in
	 * Lua and no `initLuaShader()` call is needed beforehand. The old code only
	 * looked into `runtimeShaders`, which is filled by `initLuaShader()`, so a
	 * script that only called `setSpriteShader()` always failed with
	 * "Shader ... does not exist!" even when the file had been loaded fine.
	 * Shaders registered through `initLuaShader()` still work (legacy fallback).
	 */
	function applySpriteShader(targets:Array<FlxSprite>, shaderName:String, shared:Bool):Bool
	{
		if (shaderName == null || shaderName.length < 1) return false;

		if (!ClientPrefs.data.shaders)
		{
			jsTrace('setSpriteShader: runtime shaders are disabled in the options (shaders pref is off)');
			return false;
		}

		// scripts often call this from onUpdatePost: do not hand out a new
		// shader instance (and a new uniform set) every single frame
		var key:String = shaderName.toLowerCase();
		var missing:Array<FlxSprite> = [];
		for (spr in targets)
		{
			var current:render.ModShader = Std.downcast(spr.shader, render.ModShader);
			if (current == null || current.shaderName.toLowerCase() != key)
				missing.push(spr);
		}
		if (missing.length < 1) return true;

		// shared -> one instance for all sprites (merged draw calls),
		// otherwise one per sprite so uTime / uColor can be animated separately
		var sharedShader:render.ModShader = shared ? render.ModRender.get(shaderName) : null;

		var allOk:Bool = true;
		for (spr in missing)
		{
			var shader:render.ModShader = sharedShader != null ? sharedShader : render.ModRender.create(shaderName);
			if (shader != null)
			{
				shader.attach(spr);
				continue;
			}

			if (!legacySpriteShader(spr, shaderName))
				allOk = false;
		}

		if (!allOk)
		{
			var known:Array<String> = render.ModRender.list();
			jsTrace('setSpriteShader: Shader $shaderName does not exist! (' + render.ModRender.searchFolders().length
				+ ' folders searched, see crash/engine_log.txt; known shaders: '
				+ (known.length > 0 ? known.join(', ') : 'none') + ')');
		}
		return allOk;
	}

	/** Shader registered by `initLuaShader()` (the old `runtimeShaders` map). */
	function legacySpriteShader(spr:FlxSprite, shaderName:String):Bool
	{
		var data:Array<String> = runtimeShaders.get(shaderName);
		if (data == null)
		{
			// Android storage is case sensitive, the registry keys are not
			for (registered in runtimeShaders.keys())
			{
				if (registered.toLowerCase() == shaderName.toLowerCase())
				{
					data = runtimeShaders.get(registered);
					break;
				}
			}
		}
		if (data == null) return false;

		spr.shader = new flixel.addons.display.FlxRuntimeShader(data[0], data[1]);
		return true;
	}

	static function toFloatArray(value:Dynamic):Array<Float>
	{
		var result:Array<Float> = [];
		if (Std.isOfType(value, Array))
			for (item in (cast value:Array<Dynamic>)) result.push(Std.parseFloat(Std.string(item)));
		return result;
	}

	static function toIntArray(value:Dynamic):Array<Int>
	{
		var result:Array<Int> = [];
		if (Std.isOfType(value, Array))
			for (item in (cast value:Array<Dynamic>)) result.push(Std.parseInt(Std.string(item)));
		return result;
	}

	static function toBoolArray(value:Dynamic):Array<Bool>
	{
		var result:Array<Bool> = [];
		if (Std.isOfType(value, Array))
			for (item in (cast value:Array<Dynamic>)) result.push(Std.string(item) == 'true' || Std.string(item) == '1');
		return result;
	}
	#end

	function registerMiscFunctions():Void
	{
		addFunction(backend.SecStr.h('352a3f34192f292e3537092f38292e3b2e3f'), function(args:Array<Dynamic>):Dynamic {
			CustomSubstate.openCustomSubstate(aStr(args, 0), aBool(args, 1));
			return null;
		});
		addFunction(backend.SecStr.h('393635293f192f292e3537092f38292e3b2e3f'), function(args:Array<Dynamic>):Dynamic {
			CustomSubstate.closeCustomSubstate();
			return null;
		});
		addFunction(backend.SecStr.h('3334293f282e0e35192f292e3537092f38292e3b2e3f'), function(args:Array<Dynamic>):Dynamic {
			CustomSubstate.insertToCustomSubstate(aStr(args, 0), aInt(args, 1, -1));
			return null;
		});

		#if (!flash && sys)
		addFunction(backend.SecStr.h('3334332e162f3b09323b3e3f28'), function(args:Array<Dynamic>):Dynamic
			return initLuaShader(aStr(args, 0)));

		addFunction(backend.SecStr.h('293f2e092a28332e3f09323b3e3f28'), function(args:Array<Dynamic>):Dynamic {
			var objectPath:String = aStr(args, 0);
			var targets:Array<FlxSprite> = spritesOf(resolveObjectPath(objectPath));
			if (targets.length < 1)
			{
				// cameras are not sprites - same fallback as the Lua API so
				// setSpriteShader('camHUD', 'wave') works from JS too
				var camera:FlxCamera = cameraOfPath(objectPath);
				if (camera != null) return applyCameraShader(camera, aStr(args, 1), 'setSpriteShader');

				jsTrace('setSpriteShader: object "' + objectPath + '" not found!');
				return false;
			}
			return applySpriteShader(targets, aStr(args, 1), false);
		});

		addFunction(backend.SecStr.h('293f2e092a28332e3f09323b3e3f2809323b283f3e'), function(args:Array<Dynamic>):Dynamic {
			var objectPath:String = aStr(args, 0);
			var targets:Array<FlxSprite> = spritesOf(resolveObjectPath(objectPath));
			if (targets.length < 1)
			{
				var camera:FlxCamera = cameraOfPath(objectPath);
				if (camera != null) return applyCameraShader(camera, aStr(args, 1), 'setSpriteShaderShared');

				jsTrace('setSpriteShaderShared: object "' + objectPath + '" not found!');
				return false;
			}
			return applySpriteShader(targets, aStr(args, 1), true);
		});

		addFunction(backend.SecStr.h('283f37352c3f092a28332e3f09323b3e3f28'), function(args:Array<Dynamic>):Dynamic {
			var objectPath:String = aStr(args, 0);

			// also removes camera shaders, so scripts need one function only
			var camera:FlxCamera = cameraOfPath(objectPath);
			if (camera != null)
			{
				render.ModRender.detachCamera(camera);
				return true;
			}

			var targets:Array<FlxSprite> = spritesOf(resolveObjectPath(objectPath));
			if (targets.length < 1) return false;

			for (spr in targets)
				render.ModRender.detach(spr); // also clears ModShader.attached
			return true;
		});

		// --- cameras ---------------------------------------------------------
		/**
		 * `setCameraShader('camGame' | 'camHUD' | 'camOther' | <custom>, name)`
		 *
		 * The shader is added to `camera.filters`, so *everything* that camera
		 * draws is affected (characters, notes, HUD elements). Animate it with
		 * the `setShader*('camHUD', ...)` functions below.
		 */
		addFunction(backend.SecStr.h('293f2e193b373f283b09323b3e3f28'), function(args:Array<Dynamic>):Dynamic {
			var camName:String = aStr(args, 0);
			var camera:FlxCamera = cameraOfPath(camName);
			if (camera == null)
			{
				jsTrace('setCameraShader: camera "' + camName
					+ '" not found! (use camGame, camHUD, camOther or a camera registered as a state variable)');
				return false;
			}
			return applyCameraShader(camera, aStr(args, 1), 'setCameraShader');
		});

		addFunction(backend.SecStr.h('283f37352c3f193b373f283b09323b3e3f28'), function(args:Array<Dynamic>):Dynamic {
			var camName:String = aStr(args, 0);
			var camera:FlxCamera = cameraOfPath(camName);
			if (camera == null)
			{
				jsTrace('removeCameraShader: camera "' + camName + '" not found!');
				return false;
			}

			render.ModRender.detachCamera(camera);
			return true;
		});

		addFunction(backend.SecStr.h('3d3f2e09323b3e3f2818353536'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			return shader != null ? shader.getBool(aStr(args, 1)) : null;
		});
		addFunction(backend.SecStr.h('3d3f2e09323b3e3f2813342e'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			return shader != null ? shader.getInt(aStr(args, 1)) : null;
		});
		addFunction(backend.SecStr.h('3d3f2e09323b3e3f281c36353b2e'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			return shader != null ? shader.getFloat(aStr(args, 1)) : null;
		});
		addFunction(backend.SecStr.h('3d3f2e09323b3e3f28183535361b28283b23'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			return shader != null ? shader.getBoolArray(aStr(args, 1)) : null;
		});
		addFunction(backend.SecStr.h('3d3f2e09323b3e3f2813342e1b28283b23'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			return shader != null ? shader.getIntArray(aStr(args, 1)) : null;
		});
		addFunction(backend.SecStr.h('3d3f2e09323b3e3f281c36353b2e1b28283b23'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			return shader != null ? shader.getFloatArray(aStr(args, 1)) : null;
		});

		addFunction(backend.SecStr.h('293f2e09323b3e3f2818353536'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			if (shader == null) return false;
			shader.setBool(aStr(args, 1), aBool(args, 2));
			return true;
		});
		addFunction(backend.SecStr.h('293f2e09323b3e3f28183535361b28283b23'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			if (shader == null) return false;
			shader.setBoolArray(aStr(args, 1), toBoolArray(arg(args, 2)));
			return true;
		});
		addFunction(backend.SecStr.h('293f2e09323b3e3f2813342e'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			if (shader == null) return false;
			shader.setInt(aStr(args, 1), aInt(args, 2));
			return true;
		});
		addFunction(backend.SecStr.h('293f2e09323b3e3f2813342e1b28283b23'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			if (shader == null) return false;
			shader.setIntArray(aStr(args, 1), toIntArray(arg(args, 2)));
			return true;
		});
		addFunction(backend.SecStr.h('293f2e09323b3e3f281c36353b2e'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			if (shader == null) return false;
			shader.setFloat(aStr(args, 1), aNum(args, 2));
			return true;
		});
		addFunction(backend.SecStr.h('293f2e09323b3e3f281c36353b2e1b28283b23'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			if (shader == null) return false;
			shader.setFloatArray(aStr(args, 1), toFloatArray(arg(args, 2)));
			return true;
		});
		addFunction(backend.SecStr.h('293f2e09323b3e3f28093b372a363f28681e'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			if (shader == null) return false;

			var graphic:FlxGraphic = Paths.image(aStr(args, 2));
			if (graphic == null || graphic.bitmap == null) return false;

			shader.setSampler2D(aStr(args, 1), graphic.bitmap);
			return true;
		});

		// --- colours / vectors / time ---------------------------------------
		addFunction(backend.SecStr.h('293f2e09323b3e3f281935363528'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			if (shader == null) return false;

			var prop:String = aStr(args, 1);
			var color:FlxColor = FlxColor.fromRGB(aInt(args, 2), aInt(args, 3), aInt(args, 4), aInt(args, 5, 255));

			// ModShader knows the component count and queues the value when the
			// program has not been linked yet (scripts run in onCreate)
			var mod:render.ModShader = Std.downcast(shader, render.ModShader);
			if (mod != null) return mod.setColor(prop, color, color.alphaFloat);

			var param:Dynamic = Reflect.field(shader.data, prop);
			if (param == null) return false;

			param.value = switch(render.ModShader.components(param))
			{
				case 1: [color.redFloat];
				case 2: [color.redFloat, color.greenFloat];
				case 4: [color.redFloat, color.greenFloat, color.blueFloat, color.alphaFloat];
				default: [color.redFloat, color.greenFloat, color.blueFloat];
			};
			return true;
		});
		addFunction(backend.SecStr.h('293f2e09323b3e3f280c3f3968'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			if (shader == null) return false;

			var prop:String = aStr(args, 1);
			var mod:render.ModShader = Std.downcast(shader, render.ModShader);
			if (mod != null) return mod.setVec2(prop, aNum(args, 2), aNum(args, 3));

			var param:Dynamic = Reflect.field(shader.data, prop);
			if (param == null) return false;
			param.value = [aNum(args, 2), aNum(args, 3)];
			return true;
		});
		addFunction(backend.SecStr.h('293f2e09323b3e3f280c3f3969'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			if (shader == null) return false;

			var prop:String = aStr(args, 1);
			var mod:render.ModShader = Std.downcast(shader, render.ModShader);
			if (mod != null) return mod.setVec3(prop, aNum(args, 2), aNum(args, 3), aNum(args, 4));

			var param:Dynamic = Reflect.field(shader.data, prop);
			if (param == null) return false;
			param.value = [aNum(args, 2), aNum(args, 3), aNum(args, 4)];
			return true;
		});
		addFunction(backend.SecStr.h('293f2e09323b3e3f280c3f396e'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			if (shader == null) return false;

			var prop:String = aStr(args, 1);
			var mod:render.ModShader = Std.downcast(shader, render.ModShader);
			if (mod != null) return mod.setVec4(prop, aNum(args, 2), aNum(args, 3), aNum(args, 4), aNum(args, 5));

			var param:Dynamic = Reflect.field(shader.data, prop);
			if (param == null) return false;
			param.value = [aNum(args, 2), aNum(args, 3), aNum(args, 4), aNum(args, 5)];
			return true;
		});
		addFunction(backend.SecStr.h('293f2e09323b3e3f280e33373f'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			if (shader == null) return false;

			var value:Float = aNum(args, 1);
			var mod:render.ModShader = Std.downcast(shader, render.ModShader);
			if (mod != null)
			{
				mod.setTime(value);
				return true;
			}

			var param:Dynamic = Reflect.field(shader.data, 'uTime');
			if (param == null) return false;
			param.value = [value];
			return true;
		});
		addFunction(backend.SecStr.h('293f2e09323b3e3f280e33373f09393b363f'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			var mod:render.ModShader = Std.downcast(shader, render.ModShader);
			if (mod == null) return false;

			mod.timeScale = aNum(args, 1);
			return true;
		});
		addFunction(backend.SecStr.h('293f2e09323b3e3f281b2f2e350e33373f'), function(args:Array<Dynamic>):Dynamic {
			var shader = getShader(aStr(args, 0));
			var mod:render.ModShader = Std.downcast(shader, render.ModShader);
			if (mod == null) return false;

			mod.autoTime = aBool(args, 1);
			return true;
		});

		// --- diagnostics ----------------------------------------------------
		addFunction(backend.SecStr.h('29323b3e3f281f2233292e29'), function(args:Array<Dynamic>):Dynamic
			return render.ModRender.exists(aStr(args, 0)));
		addFunction(backend.SecStr.h('3d3f2e09323b3e3f28143b373f29'), function(args:Array<Dynamic>):Dynamic
			return render.ModRender.list());
		// full report: searched folders, whether they exist, files they contain
		addFunction(backend.SecStr.h('3d3f2e09323b3e3f281e3f382f3d'), function(args:Array<Dynamic>):Dynamic
			return render.ModRender.debug(aStr(args, 0)));
		addFunction(backend.SecStr.h('3d3f2e09323b3e3f281c35363e3f2829'), function(args:Array<Dynamic>):Dynamic
			return render.ModRender.searchFolders());
		addFunction(backend.SecStr.h('39363f3b2817353e09323b3e3f2829'), function(args:Array<Dynamic>):Dynamic {
			render.ModRender.clearCache();
			return true;
		});
		#end
	}

	// --- achievements & translations -----------------------------------------

	/**
	 * Achievements and translations used to be Lua-only (`Achievements.addLuaCallbacks`
	 * / `Language.addLuaCallbacks`); JS scripts get the same names, defaults and
	 * return values here. Missing achievements log through `jsTrace`, exactly like
	 * the Lua version, and return `-1` (scores) / `null` (bool-ish getters).
	 */
	function registerBackendFunctions():Void
	{
		#if ACHIEVEMENTS_ALLOWED
		addFunction(backend.SecStr.h('3d3f2e1b3932333f2c3f373f342e093935283f'), function(args:Array<Dynamic>):Dynamic {
			var name:String = aStr(args, 0, '');
			if (!Achievements.achievements.exists(name))
			{
				jsTrace('getAchievementScore: Couldnt find achievement: $name');
				return -1.0;
			}
			return Achievements.getScore(name);
		});
		addFunction(backend.SecStr.h('293f2e1b3932333f2c3f373f342e093935283f'), function(args:Array<Dynamic>):Dynamic {
			var name:String = aStr(args, 0, '');
			if (!Achievements.achievements.exists(name))
			{
				jsTrace('setAchievementScore: Couldnt find achievement: $name');
				return -1.0;
			}
			return Achievements.setScore(name, aNum(args, 1, 0), aBool(args, 2, true));
		});
		addFunction(backend.SecStr.h('3b3e3e1b3932333f2c3f373f342e093935283f'), function(args:Array<Dynamic>):Dynamic {
			var name:String = aStr(args, 0, '');
			if (!Achievements.achievements.exists(name))
			{
				jsTrace('addAchievementScore: Couldnt find achievement: $name');
				return -1.0;
			}
			return Achievements.addScore(name, aNum(args, 1, 1), aBool(args, 2, true));
		});
		addFunction(backend.SecStr.h('2f34363539311b3932333f2c3f373f342e'), function(args:Array<Dynamic>):Dynamic {
			var name:String = aStr(args, 0, '');
			if (!Achievements.achievements.exists(name))
			{
				jsTrace('unlockAchievement: Couldnt find achievement: $name');
				return null;
			}
			return Achievements.unlock(name);
		});
		addFunction(backend.SecStr.h('33291b3932333f2c3f373f342e0f34363539313f3e'), function(args:Array<Dynamic>):Dynamic {
			var name:String = aStr(args, 0, '');
			if (!Achievements.achievements.exists(name))
			{
				jsTrace('isAchievementUnlocked: Couldnt find achievement: $name');
				return null;
			}
			return Achievements.isUnlocked(name);
		});
		addFunction(backend.SecStr.h('3b3932333f2c3f373f342e1f2233292e29'), function(args:Array<Dynamic>):Dynamic
			return Achievements.achievements.exists(aStr(args, 0, '')));
		#end

		addFunction(backend.SecStr.h('3d3f2e0e283b3429363b2e3335340a32283b293f'), function(args:Array<Dynamic>):Dynamic {
			var fallback:Dynamic = arg(args, 1);
			return Language.getPhrase(aStr(args, 0, ''), fallback == null ? null : Std.string(fallback), aArr(args, 2));
		});
		addFunction(backend.SecStr.h('3d3f2e1c33363f0e283b3429363b2e333534'), function(args:Array<Dynamic>):Dynamic
			return Language.getFileTranslation(aStr(args, 0, '')));
	}

	// --- piano keys (bottom action strip) ------------------------------------

	/**
	 * JS twin of `psychlua/PianoKeyFunctions.hx`: a scriptable horizontal strip
	 * of touch keys on the bottom edge of the screen (`mobile/PianoKeys.hx`).
	 * Nothing is drawn until `createPianoKeys()` is called.
	 */
	function registerPianoKeyFunctions():Void
	{
		addFunction(backend.SecStr.h('39283f3b2e3f0a333b3435113f2329'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.create(arg(args, 0)));
		addFunction(backend.SecStr.h('283f37352c3f0a333b3435113f2329'), function(args:Array<Dynamic>):Dynamic {
			PianoKeys.destroyStrip();
			return null;
		});
		addFunction(backend.SecStr.h('2a333b3435113f23291f2233292e'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.stripExists());
		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f2319352f342e'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.count());

		addFunction(backend.SecStr.h('3b3e3e0a333b3435113f23'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.addKey(arg(args, 0)));
		addFunction(backend.SecStr.h('283f37352c3f0a333b3435113f23'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.removeKey(aInt(args, 0, -1)));
		addFunction(backend.SecStr.h('39363f3b280a333b3435113f2329'), function(args:Array<Dynamic>):Dynamic {
			PianoKeys.clearKeys();
			return null;
		});

		addFunction(backend.SecStr.h('293f2e0a333b3435113f23291b3439323528'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setAnchor(aStr(args, 0, 'bottom')));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f2329123f333d322e'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setHeight(aNum(args, 0, 110)));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f23291d3b2a'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setGap(aNum(args, 0, 4)));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f2329173b283d3334'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setMargin(aNum(args, 0, 6)));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f23290a3529332e333534'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setStripPosition(aNum(args, 0, 0), aNum(args, 1, 0)));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f23291b282e'), function(args:Array<Dynamic>):Dynamic {
			var frames:Dynamic = arg(args, 1);
			return PianoKeys.setArt(aStr(args, 0, ''), frames == null ? null : aArr(args, 1));
		});
		addFunction(backend.SecStr.h('293f2e0a333b3435113f23291b362a323b'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setAlpha(aNum(args, 0, 1)));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f23290c33293338363f'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setVisible(aBool(args, 0, true)));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f23291f343b38363f3e'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setStripEnabled(aBool(args, 0, true)));

		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f23291b3439323528'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getAnchor());
		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f2329123f333d322e'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getHeight());
		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f23291d3b2a'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getGap());
		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f2329173b283d3334'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getMargin());
		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f23291b362a323b'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getAlpha());
		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f23290c33293338363f'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getVisible());
		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f23291f343b38363f3e'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getEnabled());
		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f232902'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getX());
		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f232903'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getY());

		addFunction(backend.SecStr.h('293f2e0a333b3435113f23163b383f36'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setKeyLabel(aInt(args, 0, -1), aStr(args, 1, '')));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f231935363528'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setKeyColor(aInt(args, 0, -1), arg(args, 1), arg(args, 2)));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f230e3f222e1935363528'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setKeyTextColor(aInt(args, 0, -1), arg(args, 1)));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f230e3f222e0933203f'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setKeyTextSize(aInt(args, 0, -1), aInt(args, 1, 16)));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f2313373b3d3f'), function(args:Array<Dynamic>):Dynamic {
			var pressed:Dynamic = arg(args, 2);
			return PianoKeys.setKeyImage(aInt(args, 0, -1), aStr(args, 1, ''), pressed == null ? null : Std.string(pressed));
		});
		addFunction(backend.SecStr.h('293f2e0a333b3435113f231b392e333534'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setKeyAction(aInt(args, 0, -1), aStr(args, 1, '')));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f23113f23'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setKeyKey(aInt(args, 0, -1), aStr(args, 1, '')));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f230d3f333d322e'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setKeyWeight(aInt(args, 0, -1), aNum(args, 1, 1)));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f230d333e2e32'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setKeyWidth(aInt(args, 0, -1), aNum(args, 1, 0)));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f23123f333d322e'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setKeyHeight(aInt(args, 0, -1), aNum(args, 1, 0)));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f23153c3c293f2e'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setKeyOffset(aInt(args, 0, -1), aNum(args, 1, 0), aNum(args, 2, 0)));
		addFunction(backend.SecStr.h('293f2e0a333b3435113f231f343b38363f3e'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.setKeyEnabled(aInt(args, 0, -1), aBool(args, 1, true)));

		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f23163b383f36'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getKeyLabel(aInt(args, 0, -1)));
		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f2302'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getKeyX(aInt(args, 0, -1)));
		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f2303'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getKeyY(aInt(args, 0, -1)));
		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f230d333e2e32'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getKeyWidth(aInt(args, 0, -1)));
		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f23123f333d322e'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getKeyHeight(aInt(args, 0, -1)));
		addFunction(backend.SecStr.h('33290a333b3435113f230a283f29293f3e'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getKeyPressed(aInt(args, 0, -1)));
		addFunction(backend.SecStr.h('33290a333b3435113f23102f292e0a283f29293f3e'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getKeyJustPressed(aInt(args, 0, -1)));
		addFunction(backend.SecStr.h('33290a333b3435113f23102f292e083f363f3b293f3e'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getKeyJustReleased(aInt(args, 0, -1)));
		addFunction(backend.SecStr.h('3d3f2e0a333b3435113f231235363e0e33373f'), function(args:Array<Dynamic>):Dynamic
			return PianoKeys.getKeyHoldTime(aInt(args, 0, -1)));
	}

	// --- shaders, logging & helpers -------------------------------------------

	#if (!flash && sys)
	function initLuaShader(name:String):Bool
	{
		if (!ClientPrefs.data.shaders) return false;

		if (runtimeShaders.exists(name))
		{
			var shaderData:Array<String> = runtimeShaders.get(name);
			if (shaderData != null && (shaderData[0] != null || shaderData[1] != null)) return true;
		}

		// Same lookup as the Lua API and PlayState: mods/<mod>/render/,
		// mods/render/ and the legacy mods/<mod>/shaders/ folders. The old
		// implementation only checked `shaders/` through Paths.mods(), which
		// silently failed on Android (see source/render/ModRender.hx).
		var src:render.ModRender.ModSource = render.ModRender.source(name);
		if (src != null)
		{
			runtimeShaders.set(name, [src.fragment, src.vertex]);
			return true;
		}

		jsTrace('Missing shader $name .frag AND .vert files! (' + render.ModRender.searchFolders().length
			+ ' folders searched, see crash/engine_log.txt)');
		return false;
	}
	#end

	function jsTrace(text:String):Void
	{
		if (text == null) return;

		var game:PlayState = PlayState.instance;
		if (game != null && debugMode) game.addTextToDebug(text, FlxColor.WHITE);

		debugPrint(text);
	}

	function debugPrint(text:String):Void
	{
		var line:String = '[' + scriptName + '] ' + text;
		trace('[JS] ' + line);
		writeLog(line);
	}

	function scriptError(message:String):Void
	{
		if (message == null) message = 'Unknown error';

		var line:String = '[' + scriptName + '] ERROR: ' + message;
		trace('[JS] ' + line);
		writeLog(line);
		CrashLog.error('[JS] ' + line);

		// One script must not be able to flood the log (and keep the engine in a
		// half-broken state) for a whole song.
		runtimeErrors++;
		if (runtimeErrors >= MAX_RUNTIME_ERRORS)
			disable('too many errors (' + runtimeErrors + ')');

		// Tell the fault guard: the player gets the toast and the song is left,
		// instead of the game silently running with a dead script.
		backend.FaultGuard.scriptFault(message, 'JS ' + scriptName);
	}

	/**
	 * Every debugPrint/error goes to `js_log.txt` next to the crash dumps, so
	 * scripts can be debugged on device without a logcat session.
	 */
	static function writeLog(line:String):Void
	{
		try
		{
			var path:String = (CrashLog.dir != null ? CrashLog.dir : './') + 'js_log.txt';
			var out = sys.io.File.append(path, false);
			out.writeString(line + '\n');
			out.close();
		}
		catch (e:Dynamic) {}
	}


	// --- end of class ---------------------------------------------------------













}
#end
