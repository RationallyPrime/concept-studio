# ConceptStudio Third-Party Licences

ConceptStudio itself is released under the MIT License ([LICENSE](LICENSE)). The macOS app
bundles or derives from the third-party software and typefaces listed below.

---

## Blockout (PrevisCore / Shots)

Shots is derived from **Blockout** by Sam Wasserman (<https://wassermanproductions.com>), licensed
under the **Apache License, Version 2.0**. The full Blockout NOTICE and Apache-2.0 text are
bundled in `PrevisCore` and displayed in **Help → ConceptStudio Help → Credits**.

---

## Sparkle (Developer ID builds only)

Version `2.10.1` (<https://github.com/sparkle-project/Sparkle>). Included only in Developer ID
builds compiled with the `SparkleUpdates` trait.

```text
Copyright (c) 2006-2013 Andy Matuschak.
Copyright (c) 2009-2013 Elgato Systems GmbH.
Copyright (c) 2011-2014 Kornel Lesiński.
Copyright (c) 2015-2017 Mayur Pawashe.
Copyright (c) 2014 C.W. Betts.
Copyright (c) 2014 Petroules Corporation.
Copyright (c) 2014 Big Nerd Ranch.
All rights reserved.

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

EXTERNAL LICENSES IN SPARKLE:

1. bspatch.c and bsdiff.c, from bsdiff 4.3 <http://www.daemonology.net/bsdiff/>:
   Copyright 2003-2005 Colin Percival. All rights reserved. (2-Clause BSD License)

2. sais.c and sais.h, from sais-lite (2010/08/07):
   Copyright (c) 2008-2010 Yuta Mori. All Rights Reserved. (MIT License)

3. Portable C implementation of Ed25519 <https://github.com/orlp/ed25519>:
   Copyright (c) 2015 Orson Peters <orsonpeters@gmail.com>. (zlib License)

4. SUSignatureVerifier.m:
   Copyright (c) 2011 Mark Hamlin. All rights reserved. (2-Clause BSD License)
```

---

## Model Context Protocol Swift SDK

Version `1.0.0` (<https://github.com/modelcontextprotocol/swift-sdk>). New code is under the
**Apache License, Version 2.0**, and earlier contributions under the **MIT License**. It brings in
[swift-log](https://github.com/apple/swift-log), [swift-system](https://github.com/apple/swift-system),
[swift-crypto](https://github.com/apple/swift-crypto) and [swift-asn1](https://github.com/apple/swift-asn1),
all Apache License 2.0, copyright Apple Inc. and their project authors. The Apache-2.0 text is
bundled in `PrevisCore` and displayed in **Help → ConceptStudio Help → Credits**.

---

## Yams (including CYaml / libyaml)

<https://github.com/jpsim/Yams>

```text
The MIT License (MIT)

Copyright (c) 2016 JP Simard.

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

---

## ONNX Runtime

Version `1.24.2` (packaged via
<https://github.com/tryAGI/onnxruntime-swift-package-manager>, upstream
<https://github.com/microsoft/onnxruntime>).

```text
MIT License

Copyright (c) Microsoft Corporation

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## Ubuntu Sans (`UbuntuSans-Bold.ttf`)

Bundled display typeface (`app/Sources/ConceptStudio/Resources/Fonts/UbuntuSans-Bold.ttf`),
distributed under the **Ubuntu Font Licence Version 1.0** (full text also bundled in
`Resources/Fonts/UFL-1.0.txt`).

```text
UBUNTU FONT LICENCE Version 1.0

Permission is hereby granted, free of charge, to any person obtaining a copy of
the Font Software, to propagate the Font Software, subject to the conditions of
the Ubuntu Font Licence Version 1.0, including retaining the copyright notice,
this licence, and the original font name for unmodified versions.

THE FONT SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT OF COPYRIGHT, PATENT, TRADEMARK, OR
OTHER RIGHT.
```

---

## Downloaded on demand (not bundled in the app)

- **SFace (`face_recognition_sface_2021dec.onnx`)** — OpenCV Zoo face recognition model,
  Apache License 2.0, downloaded only when on-device face matching is enabled.
- **Diffusion and caption models** — downloaded onto the user's rented RunPod GPU from
  Hugging Face under each model's own licence (linked in the model picker and summarised in
  [TERMS.md](TERMS.md)).
