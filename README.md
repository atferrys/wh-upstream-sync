# Windhawk Upstream Sync

Overengineered script to sync commits from a local Windhawk mod's repository to the upstream [`ramensoftware/windhawk-mods`](https://github.com/ramensoftware/windhawk-mods) repository, with a few extra features explained below.

## Add repo as a Submodule

```shell
git submodule add https://github.com/atferrys/wh-upstream-sync
```

## Syncing

To sync the mod's repo to the upstream repository, simply run:

```shell
.\wh-upstream-sync\sync-upstream.ps1
```

While it defaults to `sync-upstream.config.ps1`, you can also specify the configuration file to use:

```shell
.\wh-upstream-sync\sync-upstream.ps1 -ConfigPath .\custom.config.ps1
```

## Configuration

In the configuration script, `sync-upstream.config.ps1`, you can set the mod's local source file to track and any custom text replacement functions, as an example: 

```powershell
@{
    LocalSourceFile = "uwp-assets-redirect.wh.cpp"

    Replacements = @{
        "refs/heads/main" = {
            param($Context)

            $hash = (git -C $Context.RepoRoot log -1 --format="%H" $Context.Commit.Hash -- "themes").Trim()

            if($hash) {
                return $hash
            }

            return $null

        }
    }
}
```

Replacement handlers receive a `$Context` containing `$Key`, `$Content`, `$Commit`, and `$RepoRoot`. Returning `$null` from the handler leaves the text unchanged.

# File Embedding

External text files can be embedded into the mod's source file via the `{@FILENAME}` notation, as an example:

```
// ==WindhawkModReadme==
{@README.md, replaced during sync}
// ==/WindhawkModReadme==
```

Comments can be written after the filename by appending a comma: `{@FILENAME, comment...}` 