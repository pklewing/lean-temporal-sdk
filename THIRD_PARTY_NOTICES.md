# Third-party notices

This project is licensed under the MIT License (see `LICENSE`). It contains
or is generated from the following third-party works.

## Temporal SDK Core and API protos

`Temporal/Proto/Generated.lean` is generated from the protobuf definitions in
[temporalio/sdk-rust](https://github.com/temporalio/sdk-rust)
(`crates/protos/protos/local` and `api_upstream`). The Rust bridge in
`bridge/` depends on the `temporalio-sdk-core`, `temporalio-client` and
`temporalio-common` crates and uses the C bridge in that repository as a
reference.

```
The MIT License

Copyright (c) 2021 Temporal Technologies, Inc. All Rights Reserved
Copyright (c) 2025 Temporal Technologies Inc.  All rights reserved.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```

## Google protobuf well-known types

`Temporal/Proto/Generated.lean` also contains code generated from
`google/protobuf/{any,duration,empty,field_mask,timestamp,wrappers}.proto`.

```
Copyright 2008 Google Inc.  All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

    * Redistributions of source code must retain the above copyright
notice, this list of conditions and the following disclaimer.
    * Redistributions in binary form must reproduce the above
copyright notice, this list of conditions and the following disclaimer
in the documentation and/or other materials provided with the
distribution.
    * Neither the name of Google Inc. nor the names of its
contributors may be used to endorse or promote products derived from
this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

## Dependencies (not vendored)

| Dependency | License | Use |
|---|---|---|
| [Lean-zh/protobuf](https://github.com/Lean-zh/protobuf) v0.4.0 | MIT | protobuf runtime and `protoc-gen-lean4` |
| Rust crates in `bridge/Cargo.lock` | MIT, Apache-2.0, BSD-3-Clause, ISC, Zlib, Unicode-3.0 and similar permissive licenses; `option-ext` under MPL-2.0 | linked into the bridge library; the allowed licenses are in `bridge/deny.toml`, checked in CI with `cargo deny check licenses` |

`option-ext` (pulled in by `temporalio-common` through `dirs`) is under the
Mozilla Public License 2.0, a file-level copyleft license: its files are
used unmodified, and their source is available at
<https://crates.io/crates/option-ext>.

A binary that links the bridge (a worker, a client) contains the Rust
crates above; keep their notices with it. `cargo about generate` in `bridge/`
can produce the full list for a binary release.
