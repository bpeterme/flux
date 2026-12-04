# Plan: storage-neutral setup

Status: proposal, not started.

## Goal

flux works with any S3-compatible object storage (Cloudflare R2, AWS S3,
Backblaze B2, MinIO, Wasabi, …). R2 is one choice in setup, not the design
target. Existing R2 setups keep working without changes.

## Where flux is R2-specific today

The storage layer is already neutral: DVC talks to an S3 endpoint, the
endpoint sits in the project's AWS profile (`endpoint_url`) and in `.dvc/flux`
(`remote.endpoint`), credentials are stored per bucket, and claudebox's
warden signs requests for any S3-compatible upstream (`auth = sigv4`).

Only setup and wording assume R2:

| Where | What | Effect for other providers |
|---|---|---|
| `flux config`, `_cfg_prompt_dvc` | asks for "Account ID"; stores `bucket:account_id` in `FLUX_DVC_REMOTES` | no way to enter an endpoint |
| `flux add` | asks for the "R2 jurisdiction" and builds `https://<account>.[eu.\|fedramp.]r2.cloudflarestorage.com` | endpoint is always R2's |
| `flux add` | `dvc remote modify … region auto` | AWS S3 rejects `auto`; it needs the bucket's region |
| `_flux_warden_setup` | no `region` in the warden resource (warden defaults to `auto`) | requests through claudebox fail on AWS S3 |
| `flux clone` | derives an account ID from the endpoint's host name and requires it | a non-R2 endpoint is refused |
| prompts, `flux doctor`, README, file header | "R2 folder", "Cloudflare R2 API credentials", "DVC remotes (Cloudflare R2)" | reads as R2-only |
| internal names | DVC remote `r2remote`, git config `flux.r2-folder` | invisible to users |

## Design

1. **A storage entry is bucket + endpoint + region.** `FLUX_DVC_REMOTES`
   entries become `bucket|endpoint|region`, e.g.
   `assets|https://s3.eu-central-1.amazonaws.com|eu-central-1`. `|` because
   endpoints contain `:` (scheme, port: `http://localhost:9000`). Old entries
   (`bucket:account_id`, no `|`) are read as R2 with the default endpoint and
   `auto`; `flux config` rewrites them in the new form the next time it saves.
2. **The provider is chosen once, in `flux config`, per storage entry:**

   ```
   Storage provider: [1] Cloudflare R2  [2] AWS S3  [3] Other (S3-compatible)
   ```

   - R2: account ID and jurisdiction (default, EU, FedRAMP) → endpoint; region `auto`
   - AWS S3: region → `https://s3.<region>.amazonaws.com`
   - Other: endpoint URL, region (default `us-east-1`, the S3 default most
     compatible services accept)

   `flux add` then only picks the storage entry and the folder; it no longer
   asks for a jurisdiction. That moves a question from every project to
   setup, where the account is entered anyway.
3. **Region goes where the endpoint goes:** into the AWS profile (`region =`)
   and the warden resource (`region =`), not as `auto` into the committed
   `.dvc/config`. `.dvc/flux` records it next to `remote.endpoint`, so
   `flux clone` on a new machine knows it.
4. **`flux clone` uses the recorded endpoint and region as they are**; the
   account-ID parsing goes.
5. **Wording:** "storage" and "storage folder" in prompts, `flux doctor`
   ("Storage" with the provider's host shown), README (lists the providers
   that are tested), and the file header.
6. **Internal names stay** (`r2remote`, `flux.r2-folder`): renaming them would
   need a migration in every project for no visible gain.

## Tests

- Unit: parsing old and new `FLUX_DVC_REMOTES` entries (an endpoint with a port); endpoint per provider;
  region in the AWS profile and in the warden resource spec.
- Integration (MinIO in Docker on CI, which the Linux job can run): `flux add`,
  push, `flux clone`, pull against a non-R2 endpoint with a real region.
- The existing R2 tests keep passing unchanged (old entries).

## Open questions

1. Should `flux add` show which storage entry it picked when there is only
   one (today it picks it silently)?
2. Is Backblaze B2 or another provider worth a named choice in the menu, or
   is "Other" enough?
3. Effort: about 2–3 hours plus the MinIO integration test (about 1 hour).
