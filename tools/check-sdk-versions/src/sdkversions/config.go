package sdkversions

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
)

type Config struct {
	Strict           bool               `json:"-"`
	UsedRepoJSON     string             `json:"usedRepoJson"`
	NixpkgsRepoJSON  string             `json:"nixpkgsRepoJson"`
	MetadataMode     string             `json:"metadataMode"`
	MetadataWritable bool               `json:"metadataWritable"`
	Configured       ConfiguredVersions `json:"configured"`
}

type ConfiguredVersions struct {
	Platforms     []string `json:"platforms"`
	BuildTools    []string `json:"buildTools"`
	PlatformTools string   `json:"platformTools"`
	Emulator      string   `json:"emulator"`
	NDK           string   `json:"ndk"`
	CmdlineTools  string   `json:"cmdlineTools"`
	CMake         []string `json:"cmake"`
}

func (c ConfiguredVersions) resolveLatest(repo RepoMetadata) ConfiguredVersions {
	resolve := func(key, version string) string {
		if version == "latest" && repo.Aliases[key] != "" {
			return repo.Aliases[key]
		}
		return version
	}
	resolveList := func(key string, versions []string) []string {
		resolved := slices.Clone(versions)
		for i, version := range resolved {
			resolved[i] = resolve(key, version)
		}
		return resolved
	}
	c.Platforms = resolveList("platforms", c.Platforms)
	c.BuildTools = resolveList("build-tools", c.BuildTools)
	c.PlatformTools = resolve("platform-tools", c.PlatformTools)
	c.Emulator = resolve("emulator", c.Emulator)
	c.NDK = resolve("ndk", c.NDK)
	c.CmdlineTools = resolve("cmdline-tools", c.CmdlineTools)
	c.CMake = resolveList("cmake", c.CMake)
	return c
}

func LoadConfig(path string) (Config, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return Config{}, err
	}

	var cfg Config
	if err := json.Unmarshal(data, &cfg); err != nil {
		return Config{}, err
	}

	if cfg.UsedRepoJSON == "" {
		return Config{}, fmt.Errorf("config missing usedRepoJson")
	}
	if cfg.NixpkgsRepoJSON == "" {
		return Config{}, fmt.Errorf("config missing nixpkgsRepoJson")
	}
	if root := os.Getenv("DEVENV_ROOT"); root != "" && cfg.MetadataWritable && !filepath.IsAbs(cfg.UsedRepoJSON) {
		cfg.UsedRepoJSON = filepath.Join(root, cfg.UsedRepoJSON)
	}
	if cfg.MetadataMode == "" {
		if cfg.MetadataWritable {
			cfg.MetadataMode = "project-local writable"
		} else {
			cfg.MetadataMode = "bundled/pinned read-only"
		}
	}

	return cfg, nil
}
