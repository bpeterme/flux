# How flux works

## Routing

Every `git commit` triggers a pre-commit hook that inspects each staged file:

```
git add .  &&  git commit -m "..."
                    │
                    ▼
            pre-commit hook
                    │
            directory pin?          ← flux pin dvc / flux pin git
         ┌──────────┴──────────┐
         │                     │
    pin → DVC             pin → Git
         │                     │
         └──────────┬──────────┘
                    │ (no pin)
        ┌───────────┴───────────┐
        │                       │
   binary file?         text but > size cap?    ← flux cap (default 5 MB)
   (any size)                   │
        │                       │
        └──────────┬────────────┘
                   │
                   ▼
             dvc add → R2          everything else
          (pointer .dvc            stays in Git
          file stays in Git)       → GitLab / GitHub / etc.
```

Binary detection uses the same heuristic as Git itself (`grep -qI`): if a file
contains null bytes it's binary. This catches `.mp4`, `.psd`, `.db`, `.zip`,
`.dmg`, and any future format automatically.

## File structure after first use

```
my-project/
├── .dvc/
│   ├── config          ← committed (bucket and folder — no secrets)
│   ├── flux            ← committed (size cap, R2 endpoint record for flux clone)
│   └── config.local    ← git-ignored (names the AWS profile; no secrets)
├── .cbox               ← committed, only with claudebox (its [warden "…"] section lets containers reach this bucket folder)
├── .gitignore          ← you maintain this; source of truth for ignores
├── .dvcignore          ← auto-generated from .gitignore, never edit manually
├── src/                ← tracked by Git → GitLab / GitHub
└── footage/
    ├── .gitignore      ← DVC adds /clip.mp4 here automatically
    ├── .dvcignore      ← auto-generated from footage/.gitignore
    ├── clip.mp4        ← git-ignored, stored in R2
    └── clip.mp4.dvc    ← tiny pointer file, tracked by Git
```
