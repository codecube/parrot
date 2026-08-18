# Models

parrot ships with three Whisper models and can run any other Whisper model
published on Hugging Face in **WhisperKit CoreML format**.

```sh
parrot models list          # what's available, what's downloaded, what's in use
parrot models use <id>      # choose the model parrot transcribes with
parrot models add <repo>    # add one from Hugging Face
parrot models download <id> # fetch the weights ahead of first use
parrot models remove <id>   # drop one you added (--purge deletes the weights)
```

`parrot --model <id>` overrides the choice for a single run without changing it.
The daemon also exposes the list in its menu bar: click the bird → **model** →
pick one. It downloads and loads in the background, keeps transcribing with the
old model until the new one is warm, and remembers the choice.

## Where things live

| What | Path |
|---|---|
| Selected model + models you added | `~/Library/Application Support/parrot/models.json` |
| Downloaded weights | `~/Library/Application Support/parrot/models/<repo>/<variant>/` |

Nothing is downloaded until a model is first used, unless you ask for it.

## Adding a model from Hugging Face

```sh
parrot models add argmaxinc/whisperkit-coreml --variant openai_whisper-medium
parrot models add yourname/whisper-base-pt-coreml --language pt --use
```

`add` inspects the repo before writing anything: it lists the model folders it
finds and refuses repos it knows WhisperKit can't load. Options:

| Option | Meaning |
|---|---|
| `--variant <folder>` | Which model folder to use, when the repo holds several. |
| `--id <id>` | What to call it locally. Defaults to the folder name minus the `openai_` prefix. |
| `--name <name>` | Label shown in the list and the menu bar. |
| `--language <code>` | Pin decoding to a language (`pt`, `es`, …). |
| `--download` | Fetch the weights now instead of on first use. |
| `--use` | Make it the model parrot transcribes with. |
| `--token <token>` | Read a private or gated repo. `HF_TOKEN` is used when set. |

### Pin the language for a fine-tune

A model fine-tuned on one language still carries Whisper's multilingual decoder,
and on a two-second dictation clip language auto-detection can guess wrong and
transcribe into the wrong language. `--language pt` pins it, which is both more
accurate and slightly faster:

```sh
parrot models add yourname/whisper-base-pt-coreml --language pt --name "Whisper Base (Portuguese)" --use
```

## The format requirement

parrot transcribes on the Apple Neural Engine through CoreML, so a model folder
in the repo has to contain compiled CoreML models:

```
<variant>/
  MelSpectrogram.mlmodelc/
  AudioEncoder.mlmodelc/
  TextDecoder.mlmodelc/
```

Repos already in that shape are tagged on the Hub — the
[`library=whisperkit` filter](https://huggingface.co/models?library=whisperkit)
lists them.

**Most Whisper fine-tunes are not.** A repo like `whisper-base-pt` published
from a `transformers` training run holds PyTorch (or `safetensors`) weights,
which parrot cannot load. `parrot models add` detects this and tells you so
rather than downloading a gigabyte of unusable weights.

## Converting a PyTorch fine-tune

Convert it once with argmax's
[whisperkittools](https://github.com/argmaxinc/whisperkittools), push the result
to a repo of your own, then point parrot at that repo:

```sh
pip install git+https://github.com/argmaxinc/whisperkittools.git

whisperkit-generate-model \
  --model-version <owner>/whisper-base-pt \
  --output-dir ./converted

# Upload the generated model folder to a repo of your own. The folder name
# becomes the variant name parrot asks for.
huggingface-cli upload <you>/whisper-base-pt-coreml ./converted/<variant-folder> <variant-folder>

parrot models add <you>/whisper-base-pt-coreml --language pt --use
```

Conversion needs a Mac with Python and takes a few minutes for a base-sized
model. It's a one-time cost per fine-tune — after that the model is just another
entry in `parrot models list`.

## Built-in models

| id | Size | Languages |
|---|---|---|
| `whisper-base.en` | 145 MB | English (default) |
| `whisper-small.en` | 488 MB | English |
| `whisper-large-v3-turbo` | 1.6 GB | Multilingual |

These come from [`argmaxinc/whisperkit-coreml`](https://huggingface.co/argmaxinc/whisperkit-coreml),
which holds many more variants than the three parrot lists — any of them can be
added by name:

```sh
parrot models add argmaxinc/whisperkit-coreml --variant openai_whisper-large-v3-v20240930
```
