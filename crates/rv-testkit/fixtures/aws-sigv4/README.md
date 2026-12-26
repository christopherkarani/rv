# AWS Signature Version 4 test vectors

Known answers for the AWS signing in `rv-keys`, read by `rv-keys/tests/signing.rs`.

- Source: https://github.com/awslabs/aws-c-auth, `tests/aws-signing-test-suite/v4/`
- Commit: `3d29adcecf5c032131acee9f4125a636d2aaea6a` (2026-10-26)
- License: Apache-2.0 (`third-party/Apache-2.0.txt`), copyright Amazon.com, Inc.
  or its affiliates.

Only the header-signing files are copied, unmodified: `context.json`,
`request.txt`, and `header-{canonical-request,string-to-sign,signature,signed-request}.txt`.
rv never presigns query strings, so the `query-*` files are left out.

The credentials in `context.json` are AWS's published example keys
(`AKIDEXAMPLE`), not real secrets.
