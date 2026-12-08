# Third-Party Notices

Afterword includes code and data adapted from the projects below. Their notices are reproduced
here as their licenses require.

## Hex (anomalyco/hex)

Afterword's iPhone keyboard (`Packages/AfterwordKeyboardKit`, `App/Keyboard`), the dictation
text cleanup and phonetic dictionary matching (`SoundAlikeSpelling`) in
`Packages/AfterwordCore/Sources/AfterwordCore/Dictation`, and the keyboard
bridge in `Packages/AfterwordCore/Sources/AfterwordCore/Keyboard` are adapted from Hex
(<https://github.com/anomalyco/hex>), including its English typing resources (`en.hextm`,
`en.hxkg`, `en.spellings`, `en.valid`, `en.names`, `never-suggest.tsv`), its neural typing
model runtime and installer (Smart context autocorrect), its Cohere Transcribe 2.0 Nano
runtime, in-keyboard loader and installer (keyboard dictation, `App/Shared/CohereNano`,
`App/Keyboard/KeyboardCohereNano.swift`, `App/iPhone/CohereNanoInstaller.swift`), and its
CC0-1.0 typing-policy test suites
(`Packages/AfterwordKeyboardKit/Tests/AfterwordKeyboardKitTests/TypingPolicySuites`).

```
MIT License

Copyright (c) 2026 Christopher Langton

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

### Data in Hex's English typing resources

Hex's English resources carry these sources, which Afterword passes on unchanged:

- **Google Books Ngram data:** word and word-pair frequencies from the Google Books Ngram
  Viewer data, version 3 (2020), by Google, licensed under
  [Creative Commons Attribution 3.0](https://creativecommons.org/licenses/by/3.0/).
- **Leipzig Corpora Collection:** newer English words and their spellings from the English
  news downloads for 2023–2025, Leipzig University and the Saxon Academy of Sciences and
  Humanities in Leipzig (D. Goldhahn, T. Eckart and U. Quasthoff, LREC 2012), licensed under
  [Creative Commons Attribution 4.0](https://creativecommons.org/licenses/by/4.0/).
- **LDNOOBW:** `never-suggest.tsv` is derived from the
  [List of Dirty, Naughty, Obscene, and Otherwise Bad Words](https://github.com/LDNOOBW/List-of-Dirty-Naughty-Obscene-and-Otherwise-Bad-Words),
  © 2012–2020 Shutterstock, Inc., and contributors, licensed under
  [Creative Commons Attribution 4.0 International](https://creativecommons.org/licenses/by/4.0/).
  Hex lowercased and classified the entries, omitted ordinary, medical and search-only terms,
  and added common slurs, inflections and spelling variants.
- **SCOWL:** English words are checked against SCOWL (Spell Checker Oriented Word Lists) and
  VarCon by Kevin Atkinson (<http://wordlist.aspell.net/>).

  ```
  Copyright 2000-2018 by Kevin Atkinson

  Permission to use, copy, modify, distribute and sell these word lists, the associated
  scripts, the output created from the scripts, and its documentation for any purpose is
  hereby granted without fee, provided that the above copyright notice appears in all
  copies and that both that copyright notice and this permission notice appear in
  supporting documentation. Kevin Atkinson makes no representations about the suitability
  of this array for any purpose. It is provided "as is" without express or implied
  warranty.
  ```

  SCOWL's inflections come from the WordNet database, which was used in the creation of
  SCOWL's Inflections database and is under the following copyright:

  ```
  This software and database is being provided to you, the LICENSEE,
  by Princeton University under the following license.  By obtaining,
  using and/or copying this software and database, you agree that you
  have read, understood, and will comply with these terms and
  conditions.:

  Permission to use, copy, modify and distribute this software and
  database and its documentation for any purpose and without fee or
  royalty is hereby granted, provided that you agree to comply with
  the following copyright notice and statements, including the
  disclaimer, and that the same appear on ALL copies of the software,
  database and documentation, including modifications that you make
  for internal use or for distribution.

  WordNet 1.6 Copyright 1997 by Princeton University.  All rights
  reserved.

  THIS SOFTWARE AND DATABASE IS PROVIDED "AS IS" AND PRINCETON
  UNIVERSITY MAKES NO REPRESENTATIONS OR WARRANTIES, EXPRESS OR
  IMPLIED.  BY WAY OF EXAMPLE, BUT NOT LIMITATION, PRINCETON
  UNIVERSITY MAKES NO REPRESENTATIONS OR WARRANTIES OF MERCHANT-
  ABILITY OR FITNESS FOR ANY PARTICULAR PURPOSE OR THAT THE USE OF THE
  LICENSED SOFTWARE, DATABASE OR DOCUMENTATION WILL NOT INFRINGE ANY
  THIRD PARTY PATENTS, COPYRIGHTS, TRADEMARKS OR OTHER RIGHTS.

  The name of Princeton University or Princeton may not be used in
  advertising or publicity pertaining to distribution of the software
  and/or database.  Title to copyright in this software, database and
  any associated documentation shall at all times remain with
  Princeton University and LICENSEE agrees to preserve same.
  ```

- **VarCon:** the American spellings are selected with the VarCon package, which was used
  to create SCOWL's American, British, Canadian, and Australian word lists. It is under the
  following copyright:

  ```
  Copyright 2000-2016 by Kevin Atkinson

  Permission to use, copy, modify, distribute and sell this array, the
  associated software, and its documentation for any purpose is hereby
  granted without fee, provided that the above copyright notice appears
  in all copies and that both that copyright notice and this permission
  notice appear in supporting documentation. Kevin Atkinson makes no
  representations about the suitability of this array for any
  purpose. It is provided "as is" without express or implied warranty.

  Copyright 2016 by Benjamin Titze

  Permission to use, copy, modify, distribute and sell this array, the
  associated software, and its documentation for any purpose is hereby
  granted without fee, provided that the above copyright notice appears
  in all copies and that both that copyright notice and this permission
  notice appear in supporting documentation. Benjamin Titze makes no
  representations about the suitability of this array for any
  purpose. It is provided "as is" without express or implied warranty.

  Since the original words lists come from the Ispell distribution:

  Copyright 1993, Geoff Kuenning, Granada Hills, CA
  All rights reserved.

  Redistribution and use in source and binary forms, with or without
  modification, are permitted provided that the following conditions
  are met:

  1. Redistributions of source code must retain the above copyright
     notice, this list of conditions and the following disclaimer.
  2. Redistributions in binary form must reproduce the above copyright
     notice, this list of conditions and the following disclaimer in the
     documentation and/or other materials provided with the distribution.
  3. All modifications to the source code must be clearly marked as
     such.  Binary redistributions based on modified source code
     must be clearly marked as modified versions in the documentation
     and/or other materials provided with the distribution.
  (clause 4 removed with permission from Geoff Kuenning)
  5. The name of Geoff Kuenning may not be used to endorse or promote
     products derived from this software without specific prior
     written permission.

  THIS SOFTWARE IS PROVIDED BY GEOFF KUENNING AND CONTRIBUTORS ``AS IS'' AND
  ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
  IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
  ARE DISCLAIMED.  IN NO EVENT SHALL GEOFF KUENNING OR CONTRIBUTORS BE LIABLE
  FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
  DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
  OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
  HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
  LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY
  OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF
  SUCH DAMAGE.
  ```

  Its other sources (12Dicts, Moby Words II, and Brian Kelk's UK English Wordlist) are in the
  public domain.

`en.names` holds capitalization shares counted in the same Google Books Ngram data.

## HexTypingLM-38M (Smart context autocorrect)

Afterword's iPhone app downloads Hex's neural typing model, **HexTypingLM-38M v1** (fp16 Core ML),
from Hex's release `ios-typing-lm-v1`
(<https://github.com/anomalyco/hex/releases/tag/ios-typing-lm-v1>), pinned by size and SHA-256.
It is not bundled with Afterword, and the release's own `LICENSES.md` is installed beside it. Anomaly
trained it from scratch (no base or teacher model) on these permissively licensed datasets:

- **FineWeb, FineWeb-Edu and FineWeb-2** (Hugging Face), licensed under the
  [Open Data Commons Attribution License v1.0 (ODC-By)](https://opendatacommons.org/licenses/by/1-0/),
  built from Common Crawl and subject to its terms of use.
- **OpenAssistant oasst1 and oasst2**, licensed under the
  [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0).
- **Aya Dataset** (Cohere Labs), licensed under the
  [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0).

## Cohere Transcribe 2.0 Nano for keyboard dictation (Hex's iOS conversion)

Afterword's iPhone app downloads Hex's Core ML conversion of **Cohere Transcribe 2.0 Nano**
(`CohereTranscribe2Nano-v1-int8.zip`: a pre-quantized 35 s `int8` encoder and an
external-embedding decoder) from Hex's release `ios-cohere-nano-v1`
(<https://github.com/anomalyco/hex/releases/tag/ios-cohere-nano-v1>), pinned by size and
SHA-256, and compiles it on the iPhone for dictation in the keyboard and the warm session. It
is not bundled with Afterword, and the release's own `LICENSES.md` is installed beside it. The
model is Cohere Labs' **cohere-transcribe-2.0-nano**
(<https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano>), licensed under the
[Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0); Hex converted and quantized
it for the Neural Engine. The code that runs and installs it is adapted from Hex under the MIT
License above.

```
Built by Cohere and Cohere Labs. iOS Core ML conversion by Hex (anomalyco/hex).

Original model:
- https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano (Apache License 2.0)
```

## Unicode emoji data

`Packages/AfterwordKeyboardKit/Sources/AfterwordKeyboardKit/Resources/emoji-index-en.txt` is
derived from Unicode CLDR annotations and Unicode emoji data, used under the Unicode License v3:

```
UNICODE LICENSE V3

COPYRIGHT AND PERMISSION NOTICE

Copyright © 1991-2026 Unicode, Inc.

NOTICE TO USER: Carefully read the following legal agreement. BY
DOWNLOADING, INSTALLING, COPYING OR OTHERWISE USING DATA FILES, AND/OR
SOFTWARE, YOU UNEQUIVOCALLY ACCEPT, AND AGREE TO BE BOUND BY, ALL OF THE
TERMS AND CONDITIONS OF THIS AGREEMENT. IF YOU DO NOT AGREE, DO NOT
DOWNLOAD, INSTALL, COPY, DISTRIBUTE OR USE THE DATA FILES OR SOFTWARE.

Permission is hereby granted, free of charge, to any person obtaining a
copy of data files and any associated documentation (the "Data Files") or
software and any associated documentation (the "Software") to deal in the
Data Files or Software without restriction, including without limitation
the rights to use, copy, modify, merge, publish, distribute, and/or sell
copies of the Data Files or Software, and to permit persons to whom the
Data Files or Software are furnished to do so, provided that either (a)
this copyright and permission notice appear with all copies of the Data
Files or Software, or (b) this copyright and permission notice appear in
associated Documentation.

THE DATA FILES AND SOFTWARE ARE PROVIDED "AS IS", WITHOUT WARRANTY OF ANY
KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT OF
THIRD PARTY RIGHTS.

IN NO EVENT SHALL THE COPYRIGHT HOLDER OR HOLDERS INCLUDED IN THIS NOTICE
BE LIABLE FOR ANY CLAIM, OR ANY SPECIAL INDIRECT OR CONSEQUENTIAL DAMAGES,
OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS,
WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION,
ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THE DATA
FILES OR SOFTWARE.

Except as contained in this notice, the name of a copyright holder shall
not be used in advertising or otherwise to promote the sale, use or other
dealings in these Data Files or Software without prior written
authorization of the copyright holder.
```

## Fluid Speech Pro (FluidVoice Labs)

Afterword offers optional on-device downloads of **Fluid Speech Pro** Core ML weights
(<https://huggingface.co/FluidVoice-Labs/fluid-speech-pro-coreml>), licensed under
[Creative Commons Attribution 4.0 International (CC BY 4.0)](https://creativecommons.org/licenses/by/4.0/):

```
Fluid Speech Pro
Copyright (c) 2026 FluidVoice. Licensed under CC BY 4.0.

This model is built on:
- NVIDIA Parakeet TDT 0.6B v3 (https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3), CC BY 4.0, NVIDIA Corporation.
- Moondream Parakeet Ultra (https://huggingface.co/moondream/parakeet-ultra), CC BY 4.0, Moondream.

Attribution for use: "Fluid Speech Pro by FluidVoice. Built on NVIDIA Parakeet TDT 0.6B v3 and Moondream Parakeet Ultra."
```

## Cohere Transcribe 2 & 2.0 Nano (Cohere Labs / FluidVoice Labs)

Afterword offers optional on-device downloads of **Cohere Transcribe 2**
(<https://huggingface.co/CohereLabs/cohere-transcribe-2.0>) and **Cohere Transcribe 2.0 Nano**
(<https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano>) for Metal 4 GPU inference on
macOS 26+, as well as 8-bit Core ML quantized exports
(<https://huggingface.co/FluidVoice-Labs/cohere-transcribe-2.0-coreml-8bit> and
<https://huggingface.co/FluidVoice-Labs/cohere-transcribe-2.0-nano-coreml-8bit>) as a Core ML
fallback, all licensed under the [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0):

```
Built by Cohere and Cohere Labs. Core ML fallback quantized by FluidVoice.

Original models:
- https://huggingface.co/CohereLabs/cohere-transcribe-2.0 (Apache License 2.0)
- https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano (Apache License 2.0)

Attribution: "Built by Cohere, quantized by FluidVoice."
```

## cohere-metal (BradleyFarquharson/cohere-metal)

Afterword's native macOS 26+ Metal 4 GPU shaders (`App/Shared/CohereMetal/CohereMetalKernels.metal`)
and GPU execution runner (`App/Shared/CohereMetal/CohereMetalEngine.swift`) are adapted from
`cohere-metal` (<https://github.com/BradleyFarquharson/cohere-metal>), extended by Afterword for
Cohere Transcribe 2.0 (2B), all 14 languages, pure-Swift safetensors conversion, and GPU word
alignment heads:

```
MIT License

Copyright (c) 2026 Bradley Farquharson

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
