/******************************************************************************
    Copyright (C) 2026 pkv <pkv@obsproject.com>
    This file is part of obs-vst3.
    It uses the Steinberg VST3 SDK, which is licensed under MIT license.
    See https://github.com/steinbergmedia/vst3sdk for details.
    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.
    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.
    You should have received a copy of the GNU General Public License
    along with this program.  If not, see <http://www.gnu.org/licenses/>.
******************************************************************************/

#include <VST3Scanner.h>

#include <obs-module.h>
#include <util/bmem.h>
#include <util/pipe.h>
#include <util/platform.h>

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <filesystem>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#ifdef _WIN32
#include <windows.h>
#include <fcntl.h>
#include <io.h>
#define VST3_SCANNER "obs-vst3-scanner.exe"
#else
#include <fcntl.h>
#include <unistd.h>
#define VST3_SCANNER "obs-vst3-scanner"
#endif

VST3Scanner *list;
std::string vst3ConfigPath = "";

#define PROBE_ARG "--probe"

// Points fd at the null device, so that whatever plugin code writes there never reaches the pipes our parent reads.
// Returns a duplicate of the original descriptor, or -1.
static int silenceFd(int fd)
{
#ifdef _WIN32
	int saved = _dup(fd);
	int nullFd = _open("NUL", _O_WRONLY);
	if (nullFd != -1) {
		_dup2(nullFd, fd);
		_close(nullFd);
	}
#else
	int saved = dup(fd);
	int nullFd = open("/dev/null", O_WRONLY);
	if (nullFd != -1) {
		dup2(nullFd, fd);
		close(nullFd);
	}
#endif
	return saved;
}

static void closeFd(int fd)
{
#ifdef _WIN32
	_close(fd);
#else
	close(fd);
#endif
}

static void writeAll(int fd, const char *data, size_t len)
{
	while (len > 0) {
#ifdef _WIN32
		int written = _write(fd, data, static_cast<unsigned int>(len));
#else
		ssize_t written = write(fd, data, len);
#endif
		if (written <= 0) {
			return;
		}
		data += written;
		len -= static_cast<size_t>(written);
	}
}

/* Probe mode: load a single module from its binary and print its classes as JSON on stdout.
 * Each binary is loaded in its own process, so a plugin that crashes or misbehaves while being loaded
 * only loses its own entry instead of ending the whole scan. */
static int probeModule(const char *bundlePath)
{
	int out = silenceFd(1);
	int err = silenceFd(2);
	if (err != -1) {
		closeFd(err);
	}
	if (out == -1) {
		return EXIT_FAILURE;
	}

	VST3Scanner scanner;
	// Never unload the module: some plugins (e.g. Native Instruments) keep threads running that crash once the
	// module exit has torn down their state. The process ends right after the result is written.
	scanner.retainModules = true;
	try {
		scanner.addModuleClasses(bundlePath);
	} catch (...) {
		scanner.pluginList.clear();
	}

	obs_data_t *root = obs_data_create();
	obs_data_array_t *arr = obs_data_array_create();
	for (const auto &p : scanner.pluginList) {
		obs_data_t *obj = obs_data_create();
		obs_data_set_string(obj, "name", p.name.c_str());
		obs_data_set_string(obj, "id", p.id.c_str());
		obs_data_set_bool(obj, "discardable", p.discardable);
		obs_data_set_bool(obj, "isFX", p.isFX);
		obs_data_array_push_back(arr, obj);
		obs_data_release(obj);
	}
	obs_data_set_array(root, "classes", arr);
	obs_data_array_release(arr);

	const char *json = obs_data_get_json(root);
	writeAll(out, json, strlen(json));
	writeAll(out, "\n", 1);

	// Skip static destructors and module unloading, see above.
	std::_Exit(EXIT_SUCCESS);
}

static bool loadModuleOutOfProcess(VST3Scanner &scanner, const std::string &bundlePath)
{
	char *exe = os_get_executable_path_ptr(VST3_SCANNER);
	if (!exe) {
		return scanner.addModuleClasses(bundlePath);
	}
	os_process_args_t *args = os_process_args_create(exe);
	bfree(exe);
	os_process_args_add_arg(args, PROBE_ARG);
	os_process_args_add_arg(args, bundlePath.c_str());

	os_process_pipe_t *pipe = os_process_pipe_create2(args, "r");
	os_process_args_destroy(args);
	if (!pipe) {
		fprintf(stderr, "[VST3 Scanner] Could not start a process to scan %s\n", bundlePath.c_str());
		return false;
	}

	std::string output;
	char buf[4096];
	size_t len;
	while ((len = os_process_pipe_read(pipe, reinterpret_cast<uint8_t *>(buf), sizeof(buf))) > 0) {
		output.append(buf, len);
	}
	os_process_pipe_destroy(pipe);

	obs_data_t *root = output.empty() ? nullptr : obs_data_create_from_json(output.c_str());
	if (!root) {
		fprintf(stderr, "[VST3 Scanner] Skipped %s: the plugin crashed while being scanned\n",
			bundlePath.c_str());
		return false;
	}

	const std::string pluginName = std::filesystem::u8path(bundlePath).stem().u8string();
	size_t added = 0;
	obs_data_array_t *arr = obs_data_get_array(root, "classes");
	size_t count = obs_data_array_count(arr);
	for (size_t i = 0; i < count; ++i) {
		obs_data_t *obj = obs_data_array_item(arr, i);
		VST3ClassInfo entry;
		entry.name = obs_data_get_string(obj, "name");
		entry.id = obs_data_get_string(obj, "id");
		entry.path = bundlePath;
		entry.pluginName = pluginName;
		entry.discardable = obs_data_get_bool(obj, "discardable");
		entry.isFX = obs_data_get_bool(obj, "isFX");
		obs_data_release(obj);

		if (entry.id.empty()) {
			continue;
		}
		scanner.pluginList.push_back(std::move(entry));
		++scanner.classCount[bundlePath];
		++added;
	}
	obs_data_array_release(arr);
	obs_data_release(root);

	return added > 0;
}

static bool vst3CacheSave()
{
	if (!list) {
		return false;
	}

	if (vst3ConfigPath.empty()) {
		return false;
	}

	obs_data_t *root = obs_data_create();
	obs_data_array_t *arr = obs_data_array_create();

	for (const auto &p : list->pluginList) {
		obs_data_t *obj = obs_data_create();
		obs_data_set_string(obj, "name", p.name.c_str());
		obs_data_set_string(obj, "id", p.id.c_str());
		obs_data_set_string(obj, "path", p.path.c_str());
		obs_data_set_string(obj, "pluginName", p.pluginName.c_str());
		obs_data_set_bool(obj, "discardable", p.discardable);
		obs_data_set_bool(obj, "isFX", p.isFX);
		obs_data_array_push_back(arr, obj);
		obs_data_release(obj);
	}

	obs_data_set_int(root, "version", 1);
	obs_data_set_array(root, "plugins", arr);
	obs_data_array_release(arr);

	bool saved = obs_data_save_json_safe(root, vst3ConfigPath.c_str(), "tmp", "bak");
	obs_data_release(root);

	return saved;
}

static bool vst3CacheLoad()
{
	if (vst3ConfigPath.empty()) {
		return false;
	}

	obs_data_t *root = obs_data_create_from_json_file_safe(vst3ConfigPath.c_str(), "bak");

	if (!root) {
		return false;
	}

	obs_data_array_t *jsonPluginList = obs_data_get_array(root, "plugins");
	if (!jsonPluginList) {
		obs_data_release(root);
		return false;
	}

	list->pluginList.clear();
	list->classCount.clear();

	std::unordered_map<std::string, ModuleCache> modules;

	size_t jsonPluginNumber = obs_data_array_count(jsonPluginList);
	for (size_t i = 0; i < jsonPluginNumber; ++i) {
		obs_data_t *obj = obs_data_array_item(jsonPluginList, i);
		VST3ClassInfo classInfo;

		classInfo.name = obs_data_get_string(obj, "name");
		classInfo.id = obs_data_get_string(obj, "id");
		classInfo.path = obs_data_get_string(obj, "path");
		classInfo.pluginName = obs_data_get_string(obj, "pluginName");
		classInfo.discardable = obs_data_get_bool(obj, "discardable");
		classInfo.isFX = obs_data_get_bool(obj, "isFX");

		obs_data_release(obj);

		if (classInfo.path.empty()) {
			continue;
		}

		try {
			if (!std::filesystem::exists(std::filesystem::u8path(classInfo.path))) {
				continue;
			}
		} catch (const std::filesystem::filesystem_error &e) {
			blog(LOG_ERROR, "[VST3 Scanner] Cannot access %s: %s", classInfo.path.c_str(), e.what());
			continue;
		}

		auto &m = modules[classInfo.path];
		if (classInfo.discardable) {
			m.discardable = true;
		}

		m.classes.push_back(std::move(classInfo));
	}

	obs_data_array_release(jsonPluginList);
	obs_data_release(root);

	list->updateModulesList(modules);

	for (auto &[modulePath, m] : modules) {
		// if a module has the flag kClassesDiscardable, the SDK compels us to do a full load from binary, duh ...
		if (m.discardable) {
			list->loadModuleClasses(modulePath);
		} else {
			for (auto &classInfo : m.classes) {
				list->pluginList.push_back(classInfo);
				++list->classCount[modulePath];
			}
		}
	}

	list->sort();

	return !list->pluginList.empty();
}

static bool scanVst3List()
{
	try {
		using clock = std::chrono::steady_clock;
		auto start = clock::now();

		bool loadedFromCache = vst3CacheLoad();
		if (!loadedFromCache) {
			if (!list->scanForVST3Plugins()) {
				blog(LOG_ERROR, "[VST3 Scanner] Error when scanning for VST3.\n");
			}
		}

		size_t effectCount = 0;
		for (const auto &plugin : list->pluginList) {
			if (!plugin.isFX) {
				continue;
			}
			++effectCount;
		}
		auto end = clock::now();
		auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(end - start).count();

		fprintf(stderr, "[VST3 Scanner] %s in %lld ms, found %zu plugins\n",
			loadedFromCache ? "Loaded cache & non-cacheable VST3s" : "Completed scan",
			static_cast<long long>(ms), effectCount);
		fflush(stderr);
		return vst3CacheSave();
	} catch (const std::exception &e) {
		blog(LOG_ERROR, "[VST3 Scanner] Scan aborted by an exception: %s\n", e.what());
		return false;
	} catch (...) {
		blog(LOG_ERROR, "[VST3 Scanner] Scan aborted by an unknown exception\n");
		return false;
	}
}

bool retrieveVst3List()
{
	list = new VST3Scanner();
	list->moduleLoader = loadModuleOutOfProcess;
	if (!list->hasVST3()) {
		blog(LOG_ERROR, "[VST3 Scanner] No VST3 were found\n");
		fprintf(stdout, "NO_VST3\n");
		fflush(stdout);
		return false;
	}

	return scanVst3List();
}

#ifdef _WIN32
int wmain(int argc, wchar_t *argv_w[])
#else
int main(int argc, char *argv[])
#endif
{
#ifdef _WIN32
	char **argv;

	SetErrorMode(SEM_FAILCRITICALERRORS);
	SetSearchPathMode(BASE_SEARCH_PATH_ENABLE_SAFE_SEARCHMODE | BASE_SEARCH_PATH_PERMANENT);
	SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
	SetDllDirectoryW(L"");

	argv = static_cast<char **>(malloc(argc * sizeof(char *)));
	for (int i = 0; i < argc; i++) {
		size_t len = wcslen(argv_w[i]);
		int size;

		size = WideCharToMultiByte(CP_UTF8, 0, argv_w[i], (int)len, NULL, 0, NULL, NULL);
		argv[i] = static_cast<char *>(malloc(size + 1));
		WideCharToMultiByte(CP_UTF8, 0, argv_w[i], (int)len, argv[i], size + 1, NULL, NULL);
		argv[i][size] = 0;
	}
#endif
	setvbuf(stderr, NULL, _IONBF, 0);

	if (argc >= 3 && argv[1] && argv[2] && strcmp(argv[1], PROBE_ARG) == 0) {
		return probeModule(argv[2]);
	}

	if (argc < 2 || !argv[1]) {
		fprintf(stderr, "Usage: %s <vst3list.json>\n", argv[0]);
		return EXIT_FAILURE;
	}
	vst3ConfigPath = argv[1];

#ifdef _WIN32
	const auto separator = vst3ConfigPath.find_last_of("/\\");
#else
	const auto separator = vst3ConfigPath.find_last_of('/');
#endif
	if (separator != std::string::npos) {
		const auto directory = vst3ConfigPath.substr(0, separator + 1);

		if (os_mkdirs(directory.c_str()) == MKDIR_ERROR) {
			fprintf(stderr, "Cannot create cache directory: %s\n", directory.c_str());
			return EXIT_FAILURE;
		}
	}

	if (!retrieveVst3List()) {
		fprintf(stderr, "Scan failed\n");
		delete list;
		return EXIT_FAILURE;
	}

#ifdef _WIN32
	for (int i = 0; i < argc; i++) {
		free(argv[i]);
	}
	free(argv);
#endif
	fprintf(stdout, "VST3_SCAN_DONE\n");
	std::fflush(stdout);
	delete list;
	return EXIT_SUCCESS;
}
