# Third-Party Notices

Afterword includes code and data adapted from the projects below, links some of them as Swift
packages, and downloads the models described below on the device. Their notices are reproduced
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
`App/Keyboard/KeyboardCohereNano.swift`), its `CleanupTaggerV3.1` cleanup runtime (Fast Local
cleanup, `Packages/AfterwordCore/Sources/AfterwordCore/Dictation/CleanupTagger`), the installer
and archive reader all three models share (`PinnedModelInstaller` and `ModelZipArchive` in
`Packages/AfterwordCore/Sources/AfterwordCore/Models`), and its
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

## Jex (joelhooks/jex)

The keyboard's literal-field check (`KeyboardFieldPolicy`, in
`Packages/AfterwordKeyboardKit/Sources/AfterwordKeyboardKit/Support/KeyboardFieldPolicy.swift`),
which keeps username, email, URL, password, code and card fields exactly as typed, the
Passwords chip in email fields (`KeyboardClipboardTracker.expectsLogin` and `offer`, in
`FullKeyboard/KeyboardClipboard.swift`), the vocabulary index and the forward-autocorrect
learning-cache fix (`AutocorrectEngine.VocabularyIndex` in
`FullKeyboard/Autocorrect/AutocorrectEngine+Vocabulary.swift`, `TypingJournal.record` in
`FullKeyboard/TypingJournal.swift`, and `TypingLearning.derive` in
`FullKeyboard/TypingJournalLearning.swift`), and Pull down to undo autocorrect
(`FullKeyboard/StripPullUndo.swift`, the strip's pull in `FullKeyboard/KeyboardStripView.swift`,
and `undoCorrectionFromPull` in `FullKeyboard/Engine/FullKeyboardEngine+Revert.swift`) are
adapted from Jex (<https://github.com/joelhooks/jex>), a fork of Hex released under Hex's MIT
License, reproduced above.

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

## Hex CleanupTaggerV3.1 (Fast Local cleanup)

Afterword's Mac and iPhone apps download Hex's dictation cleanup model, **CleanupTaggerV3.1**
(`HexCleanupTagger-3-macos.zip`: an INT8 Core ML token tagger with its tokenizer and decoding
weights), from Hex's release `model-cleanup-tagger-3`
(<https://github.com/anomalyco/hex/releases/tag/model-cleanup-tagger-3>), pinned by size and
SHA-256, and compile it on the device. It is not bundled with Afterword. Anomaly fine-tuned it
from **Ettin encoder 32M** by the Johns Hopkins University Center for Language and Speech
Processing (`jhu-clsp/ettin-encoder-32m`, <https://huggingface.co/jhu-clsp/ettin-encoder-32m>, a
ModernBERT-architecture encoder), licensed under the
[Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0) (full text below); Hex's release
states the model is Apache-2.0.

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

## Cohere Transcribe 2 & 2.0 Nano (Cohere Labs)

Afterword offers optional on-device downloads of **Cohere Transcribe 2**
(<https://huggingface.co/CohereLabs/cohere-transcribe-2.0>) and **Cohere Transcribe 2.0 Nano**
(<https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano>) for Metal 4 GPU inference on
macOS 26+, both licensed under the [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0).
Afterword converts and quantizes the downloaded weights on the Mac:

```
Built by Cohere and Cohere Labs.

Original models:
- https://huggingface.co/CohereLabs/cohere-transcribe-2.0 (Apache License 2.0)
- https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano (Apache License 2.0)
```

## cohere-metal (BradleyFarquharson/cohere-metal)

Afterword's native macOS 26+ Metal 4 GPU shaders (`App/Shared/CohereMetal/CohereMetalKernels.metal`)
and GPU execution runner (`App/Shared/CohereMetal/CohereMetalEngine.swift`) are adapted from
`cohere-metal` (<https://github.com/BradleyFarquharson/cohere-metal>), extended by Afterword for
Cohere Transcribe 2.0 (2B), all 14 languages, pure-Swift safetensors conversion, and GPU word
alignment heads. The repetition-loop recovery and silence gate
(`Packages/AfterwordCore/Sources/AfterwordCore/Transcription/CohereLoopGuard.swift`) are adapted
from the same project:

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

## FluidAudio (FluidInference/FluidAudio)

Afterword's Parakeet and Fluid Speech Pro transcription, Mac dictation, Parakeet CTC vocabulary
boosting, Background Noise Cleaner (LocalVQE), and On-Device Speaker Identification
(`OfflineDiarizerManager`) run on FluidAudio (<https://github.com/FluidInference/FluidAudio>,
version 0.18.5), which Afterword links as a Swift package. FluidAudio is licensed under the
Apache License 2.0; its full text is reproduced under "Apache License 2.0" below.

FluidAudio includes these third-party components, listed in its `ThirdPartyLicenses` directory:

- **fastcluster** (hierarchical clustering for speaker identification):

  ```
  Copyright:
    * Until package version 1.1.23: © 2011 Daniel Müllner <https://danifold.net>
    * All changes from version 1.1.24 on: © Google Inc. <https://www.google.com>
  All rights reserved.

  Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met:

    * Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer.
    * Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials provided with the distribution.

  THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
  ```

- **VBx** (Bayesian HMM speaker clustering), licensed under the Apache License 2.0.
- **NeMo text processing** (`NemoTextProcessing`, from
  <https://github.com/FluidInference/text-processing-rs>, Apache License 2.0), which contains
  grammars derived from NVIDIA NeMo Text Processing (Copyright (c) NVIDIA CORPORATION &
  AFFILIATES, Apache License 2.0) and links rustfst (Copyright (c) Alexandre Caulier and the
  rustfst contributors), flate2 (Copyright (c) Alex Crichton and the flate2 contributors), and
  other Rust crates, each under the MIT License or the Apache License 2.0.
- **Text-to-speech front ends** (Kokoro and LuxTTS): Afterword does not use FluidAudio's
  text-to-speech, and Afterword's build phases strip `FluidAudio_LuxTtsG2pResources.bundle`
  (eSpeak NG / FrequencyWords pronunciation data) so none of those TTS resource files are shipped
  in any Afterword app or extension bundle.

### Models downloaded through FluidAudio

Afterword downloads these Core ML models on the device when you choose them; none is bundled
with Afterword:

- **NVIDIA Parakeet TDT 0.6B v2 and v3** (<https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2>,
  <https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3>), licensed under
  [Creative Commons Attribution 4.0 International (CC BY 4.0)](https://creativecommons.org/licenses/by/4.0/),
  in Core ML conversions by FluidInference (`FluidInference/parakeet-tdt-0.6b-v2-coreml`,
  `FluidInference/parakeet-tdt-0.6b-v3-coreml`), with the Parakeet Ultra and Parakeet Redux
  variants of v3 (`FluidInference/parakeet-ultra-coreml`, `FluidInference/parakeet-redux-coreml`).
- **Parakeet CTC 110M** for vocabulary boosting (`FluidInference/parakeet-ctc-110m-coreml`), a
  Core ML conversion of NVIDIA's Parakeet CTC model, licensed under CC BY 4.0.
- **LocalVQE** v1.2 and v1.3 noise suppression and dereverberation
  (<https://github.com/localai-org/LocalVQE>, a derivative of DeepVQE by Indenbom et al.),
  licensed under the Apache License 2.0, in FluidInference's Core ML conversion
  (`FluidInference/localvqe-coreml`).
- **Speaker diarization** (`FluidInference/speaker-diarization-coreml`): Core ML conversions of
  the pyannote segmentation and WeSpeaker embedding models behind
  `pyannote/speaker-diarization-community-1`, under the terms on their model cards.

## WhisperKit (argmaxinc/argmax-oss-swift)

Afterword's built-in Whisper transcription and on-device Whisper model management use WhisperKit
from Argmax OSS (<https://github.com/argmaxinc/argmax-oss-swift>, version 1.1.1), which Afterword
links as a Swift package:

```
MIT License

Copyright (c) 2024 argmax, inc.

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

Argmax OSS notes that portions of it (under `Sources/ArgmaxCore/External`) are derived from
swift-transformers (<https://github.com/huggingface/swift-transformers>), Copyright 2022 Hugging
Face SAS, modified by Argmax, Inc., and licensed under the Apache License 2.0 (full text below).

## OpenAI Whisper

Afterword downloads OpenAI's Whisper models (<https://github.com/openai/whisper>) on the device
in Argmax's Core ML conversions (<https://huggingface.co/argmaxinc/whisperkit-coreml>); they are
not bundled with Afterword. Whisper's code and model weights are licensed under the MIT License:

```
MIT License

Copyright (c) 2022 OpenAI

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

## TheWhisper Large v3 Turbo (TheStage AI / Enconvo Core ML)

Afterword offers an optional on-device download of **TheWhisper Large v3 Turbo** in Core ML format
from Enconvo (<https://huggingface.co/enconvo/thewhisper-large-v3-turbo-coreml>, pinned to commit
`5823379d8e53f2f33dfb9bf60fa4dc958ec132ae`), a 6-bit encoder / 8-bit decoder Core ML conversion of
TheStage AI's **TheWhisper v3** (<https://huggingface.co/TheStageAI/thewhisper-large-v3-turbo>,
commit `54ee03e5829a5b9e258f0f7ad64606bbc16706d1`, itself fine-tuned from OpenAI's MIT-licensed
`openai/whisper-large-v3-turbo`), licensed under
[Creative Commons Attribution 4.0 International (CC BY 4.0)](https://creativecommons.org/licenses/by/4.0/).
It is not bundled with Afterword and is not endorsed by TheStage AI or OpenAI.

```
TheWhisper Large v3 Turbo by TheStage AI (https://huggingface.co/TheStageAI/thewhisper-large-v3-turbo),
licensed under CC BY 4.0. Built on openai/whisper-large-v3-turbo (MIT).
Core ML conversion (6-bit AudioEncoder / 8-bit TextDecoder palettization) by Enconvo
(https://huggingface.co/enconvo/thewhisper-large-v3-turbo-coreml), licensed under CC BY 4.0.
```

## DARKO Notes

Afterword's Notes (`Packages/VaultCore`, `App/iPhone/Notes`, `App/Shared/Notes`) come from DARKO Notes, by the same
author as Afterword, licensed under the GNU General Public License, version 3 or later. The full text is in
`Packages/VaultCore/LICENSE`.

## swift-sodium and libsodium

Notes are encrypted with libsodium (<https://github.com/jedisct1/libsodium>), linked as the `Clibsodium` library of
swift-sodium (<https://github.com/jedisct1/swift-sodium>, commit `19d6edbb70bce36891993518cd399a043153007a`). Both are
licensed under the ISC License; libsodium's copyright is also Frank Denis's, from 2013.

```
ISC License

Copyright (c) 2014-2026, Frank Denis <j at pureftpd dot org>

Permission to use, copy, modify, and/or distribute this software for any
purpose with or without fee is hereby granted, provided that the above
copyright notice and this permission notice appear in all copies.

THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
```

## BIP-39 English word list

The words of a Notes Recovery Key are the English list of BIP-39
(<https://github.com/bitcoin/bips/blob/master/bip-0039.mediawiki>), published under the MIT License.

## Apache License 2.0

FluidAudio, VBx, NeMo text processing, swift-transformers, LocalVQE, and the Cohere models above
are licensed under the Apache License, Version 2.0:

```
                                 Apache License
                           Version 2.0, January 2004
                        http://www.apache.org/licenses/

   TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

   1. Definitions.

      "License" shall mean the terms and conditions for use, reproduction,
      and distribution as defined by Sections 1 through 9 of this document.

      "Licensor" shall mean the copyright owner or entity authorized by
      the copyright owner that is granting the License.

      "Legal Entity" shall mean the union of the acting entity and all
      other entities that control, are controlled by, or are under common
      control with that entity. For the purposes of this definition,
      "control" means (i) the power, direct or indirect, to cause the
      direction or management of such entity, whether by contract or
      otherwise, or (ii) ownership of fifty percent (50%) or more of the
      outstanding shares, or (iii) beneficial ownership of such entity.

      "You" (or "Your") shall mean an individual or Legal Entity
      exercising permissions granted by this License.

      "Source" form shall mean the preferred form for making modifications,
      including but not limited to software source code, documentation
      source, and configuration files.

      "Object" form shall mean any form resulting from mechanical
      transformation or translation of a Source form, including but
      not limited to compiled object code, generated documentation,
      and conversions to other media types.

      "Work" shall mean the work of authorship, whether in Source or
      Object form, made available under the License, as indicated by a
      copyright notice that is included in or attached to the work
      (an example is provided in the Appendix below).

      "Derivative Works" shall mean any work, whether in Source or Object
      form, that is based on (or derived from) the Work and for which the
      editorial revisions, annotations, elaborations, or other modifications
      represent, as a whole, an original work of authorship. For the purposes
      of this License, Derivative Works shall not include works that remain
      separable from, or merely link (or bind by name) to the interfaces of,
      the Work and Derivative Works thereof.

      "Contribution" shall mean any work of authorship, including
      the original version of the Work and any modifications or additions
      to that Work or Derivative Works thereof, that is intentionally
      submitted to Licensor for inclusion in the Work by the copyright owner
      or by an individual or Legal Entity authorized to submit on behalf of
      the copyright owner. For the purposes of this definition, "submitted"
      means any form of electronic, verbal, or written communication sent
      to the Licensor or its representatives, including but not limited to
      communication on electronic mailing lists, source code control systems,
      and issue tracking systems that are managed by, or on behalf of, the
      Licensor for the purpose of discussing and improving the Work, but
      excluding communication that is conspicuously marked or otherwise
      designated in writing by the copyright owner as "Not a Contribution."

      "Contributor" shall mean Licensor and any individual or Legal Entity
      on behalf of whom a Contribution has been received by Licensor and
      subsequently incorporated within the Work.

   2. Grant of Copyright License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      copyright license to reproduce, prepare Derivative Works of,
      publicly display, publicly perform, sublicense, and distribute the
      Work and such Derivative Works in Source or Object form.

   3. Grant of Patent License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      (except as stated in this section) patent license to make, have made,
      use, offer to sell, sell, import, and otherwise transfer the Work,
      where such license applies only to those patent claims licensable
      by such Contributor that are necessarily infringed by their
      Contribution(s) alone or by combination of their Contribution(s)
      with the Work to which such Contribution(s) was submitted. If You
      institute patent litigation against any entity (including a
      cross-claim or counterclaim in a lawsuit) alleging that the Work
      or a Contribution incorporated within the Work constitutes direct
      or contributory patent infringement, then any patent licenses
      granted to You under this License for that Work shall terminate
      as of the date such litigation is filed.

   4. Redistribution. You may reproduce and distribute copies of the
      Work or Derivative Works thereof in any medium, with or without
      modifications, and in Source or Object form, provided that You
      meet the following conditions:

      (a) You must give any other recipients of the Work or
          Derivative Works a copy of this License; and

      (b) You must cause any modified files to carry prominent notices
          stating that You changed the files; and

      (c) You must retain, in the Source form of any Derivative Works
          that You distribute, all copyright, patent, trademark, and
          attribution notices from the Source form of the Work,
          excluding those notices that do not pertain to any part of
          the Derivative Works; and

      (d) If the Work includes a "NOTICE" text file as part of its
          distribution, then any Derivative Works that You distribute must
          include a readable copy of the attribution notices contained
          within such NOTICE file, excluding those notices that do not
          pertain to any part of the Derivative Works, in at least one
          of the following places: within a NOTICE text file distributed
          as part of the Derivative Works; within the Source form or
          documentation, if provided along with the Derivative Works; or,
          within a display generated by the Derivative Works, if and
          wherever such third-party notices normally appear. The contents
          of the NOTICE file are for informational purposes only and
          do not modify the License. You may add Your own attribution
          notices within Derivative Works that You distribute, alongside
          or as an addendum to the NOTICE text from the Work, provided
          that such additional attribution notices cannot be construed
          as modifying the License.

      You may add Your own copyright statement to Your modifications and
      may provide additional or different license terms and conditions
      for use, reproduction, or distribution of Your modifications, or
      for any such Derivative Works as a whole, provided Your use,
      reproduction, and distribution of the Work otherwise complies with
      the conditions stated in this License.

   5. Submission of Contributions. Unless You explicitly state otherwise,
      any Contribution intentionally submitted for inclusion in the Work
      by You to the Licensor shall be under the terms and conditions of
      this License, without any additional terms or conditions.
      Notwithstanding the above, nothing herein shall supersede or modify
      the terms of any separate license agreement you may have executed
      with Licensor regarding such Contributions.

   6. Trademarks. This License does not grant permission to use the trade
      names, trademarks, service marks, or product names of the Licensor,
      except as required for reasonable and customary use in describing the
      origin of the Work and reproducing the content of the NOTICE file.

   7. Disclaimer of Warranty. Unless required by applicable law or
      agreed to in writing, Licensor provides the Work (and each
      Contributor provides its Contributions) on an "AS IS" BASIS,
      WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
      implied, including, without limitation, any warranties or conditions
      of TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A
      PARTICULAR PURPOSE. You are solely responsible for determining the
      appropriateness of using or redistributing the Work and assume any
      risks associated with Your exercise of permissions under this License.

   8. Limitation of Liability. In no event and under no legal theory,
      whether in tort (including negligence), contract, or otherwise,
      unless required by applicable law (such as deliberate and grossly
      negligent acts) or agreed to in writing, shall any Contributor be
      liable to You for damages, including any direct, indirect, special,
      incidental, or consequential damages of any character arising as a
      result of this License or out of the use or inability to use the
      Work (including but not limited to damages for loss of goodwill,
      work stoppage, computer failure or malfunction, or any and all
      other commercial damages or losses), even if such Contributor
      has been advised of the possibility of such damages.

   9. Accepting Warranty or Additional Liability. While redistributing
      the Work or Derivative Works thereof, You may choose to offer,
      and charge a fee for, acceptance of support, warranty, indemnity,
      or other liability obligations and/or rights consistent with this
      License. However, in accepting such obligations, You may act only
      on Your own behalf and on Your sole responsibility, not on behalf
      of any other Contributor, and only if You agree to indemnify,
      defend, and hold each Contributor harmless for any liability
      incurred by, or claims asserted against, such Contributor by reason
      of your accepting any such warranty or additional liability.

   END OF TERMS AND CONDITIONS
```
