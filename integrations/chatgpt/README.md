# Koaryu ChatGPT package source

This directory contains listing source, real Koaryu icons and the exported read-tool contract. It is **not an installable plugin or a submission-ready ZIP**. There is no verified deployed public MCP endpoint yet, so `mcp.json` is deliberately absent. The builder only creates it from an actual activated endpoint after public HTTP/discovery checks.

The four operations are `get_context`, `describe_data`, `query_data` and `get_record`. Flexible filters, related fields, groups and totals remain available within the owner's permissions. No business-write tools, embedded model service or additional Koaryu runtime dependency are introduced here.

## Check the source

From the repository root, with the existing backend development environment installed:

```sh
npm run generate:mcp-review-contract
npm run check:mcp-package-source
python3 -m unittest discover -s scripts -p test_prepare_chatgpt_package.py -v
```

`tool-contract.json` comes from the actual MCP SDK tool definitions and catalog. Generation starts no server or provider and reads no credentials. The check detects schema/annotation drift; it does not prove that a public host or ChatGPT can connect.

The source check verifies the draft listing, three starter prompts, five positive/three negative cases, exact read tools and contained square PNGs. The icons are copies of Koaryu's existing 512px and 192px brand assets. They have been inspected on light and dark backgrounds.

## Listing decisions and remaining setup

The owner selected **Koaryu Limited** as the intended publisher and the **United States and Canada** as the supported countries. The draft uses `developerName: "Koaryu Limited"` and `countries: ["US", "CA"]`. Publisher verification in the intended portal is still pending; the supplied name is not evidence that verification has completed.

For this release, the owner delegated the commerce choice. The connector is included with Koaryu at no additional connector fee and requires an existing Koaryu studio account. It offers no purchases, subscription signup, upgrades or payment processing through ChatGPT. `review.commerce` is `false`, with the account requirement and external Koaryu billing explained in `commerce_description`. This draft changes no actual Koaryu plan, price or billing configuration.

Create a JSON settings file outside Git with exactly these keys once the remaining activation and review evidence is available. Carry the selected listing values below into that file:

| Key | Required value |
| --- | --- |
| `developer_name` | `Koaryu Limited`; complete publisher verification in the intended portal before submission |
| `countries` | `["US", "CA"]`; confirm platform availability in the portal |
| `commerce` | `false`, because this connector offers no commerce |
| `commerce_description` | Copy the declaration from `plugin.json`: included with Koaryu, no additional connector fee or ChatGPT purchases, existing studio account required, Koaryu billing managed outside ChatGPT |
| `demo_recording_url` | Actual reviewer-accessible recording of the packaged version operating in ChatGPT, with readable real prompts and results |
| `urls` | Object containing all four actual published URLs: `websiteURL`, `supportURL`, `privacyPolicyURL`, `termsOfServiceURL` |
| `mcp_url` | The exact activated canonical public HTTPS `/mcp` endpoint |

No secrets belong in this settings file. Reviewer account credentials go only into secure portal fields. Never put client secrets, API keys, passwords, access/refresh tokens, dumps or customer records into the package.

The website should identify the assistant connection and Koaryu. The support page must work without a login and show the actual support inbox. The privacy policy must cover the connector's actual data practices. Inspect all four pages and the real recording in a browser; a successful HTTP response alone does not establish content or video playback.

The public website and support pages are **to be published at activation**; none exists on koaryu.app yet. Their reviewed draft source (`/ai-connections` guide and `/support` page) is kept outside main at tag `archive/chatgpt-public-guide-7b0fd68d` and must be re-checked against the released connector before a separately authorized frontend release. The connector privacy section is likewise held back until activation (see [MCP setup](../../docs/mcp-read-access.md#privacy-policy-section-to-publish-at-activation)). The builder's public-page checks expect the support page heading "Get help with Koaryu." with the support inbox and the privacy heading "AI assistants you connect". Do not enter any of these as verified URLs while they return 404 or lack that content.

## Build only after activation

Complete the activation checks in [MCP setup](../../docs/mcp-read-access.md), including ordinary sign-in, native account refusal, scope behavior, refresh/reconnect and hosted ACL matching. Public DCR remains disabled until that proof is complete. The standard OAuth flow is reused; no new token authority is added.

Then run:

```sh
npm run build:mcp-package -- --settings /absolute/private/listing-settings.json --output /absolute/private/koaryu-0.1.0.zip
```

The builder refuses missing facts, guessed/local/reserved endpoints, private DNS, a resource/audience mismatch, missing OAuth discovery/PKCE/DCR metadata, an unpublished connector privacy policy and inaccessible listing pages. It makes no credentialed request, registers no client and changes no hosted setting. It checks recording URL reachability; manually verify actual playback and coverage first. Country syntax is checked locally; the portal validates recognized codes and supported availability.

The generated `mcp.json` uses Streamable HTTP, DCR, `offline_access` as base/default scope and `oidcEnabled: false`. Do not add OpenID, identity scopes or user-info retrieval. Koaryu intentionally refuses those scopes to keep the assistant's principal separate from the owner's account.

The ZIP contains only `koaryu/plugin.json`, `koaryu/mcp.json` and the two referenced PNGs. Archive entries are deterministic. The builder reopens the actual ZIP bytes, checks the inventory, JSON and CRCs, and refuses to overwrite an existing output. It does not upload, create a private plugin, submit, publish or attest anything.

## Public tool review

OpenAI's [tool guidelines](https://developers.openai.com/plugins/plugin-guidelines) require individually reviewable operations. Here, `query_data` is one structured read operation over a fixed Koaryu catalog. It has no arbitrary SQL, command name, executable code, dynamic extension loading or business mutation. `describe_data` describes that read catalog; it cannot create a new operation. The full schema is in `tool-contract.json` and catalog meanings are in the server source.

This is our implementation rationale, not a guarantee that the directory will accept the design. The actual host scan and public review must decide. If a scan flags the generic read interface, preserve the owner's flexible questions and address the concrete finding; do not quietly narrow the product to a few fixed workflows or claim acceptance based on local tests.

Optional access to dates of birth, home addresses (including minors’ information) and free-text notes also needs explicit evaluation against the public directory’s data policies. Owner consent alone does not prove public-review eligibility; this remains an open review question without narrowing the private read product.

`readOnlyHint=true`, `destructiveHint=false` and `openWorldHint=false` describe the bounded private-studio reads. Latest-access operational metadata is recorded without retaining query contents or returned records. The package does not register a separate app identity or bundle a hidden app binding.

## Remaining review setup

See [review materials](review-materials.md) for fixture setup, the walkthrough and current case status. Preparing source is distinct from public package readiness, a portal draft, submission for review and publication. Actual ChatGPT connection, reviewer access, recording playback, scans, publisher/domain verification and authorized legal attestations remain required. Public listing does not guarantee proactive recommendations.

References: [package format](https://developers.openai.com/plugins/build/plugins), [authentication](https://developers.openai.com/plugins/build/auth), [submission](https://developers.openai.com/plugins/deploy/submission).
