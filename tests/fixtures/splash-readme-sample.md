# Splash (fixture для тестів)

Цей файл — зразок README репозиторію incoai/splash для офлайн-тестів:
мокований curl (tests/mock_docker.sh) отдає його на запит
raw.githubusercontent.com, тож ланцюжок install.sh -> generate-models.sh
-> list-models.sh відпрацьовує без мережі.

Структура таблиці повторює секцію "## Models" справжнього README.

## Models

| Model | GGUF example | MLX example |
| --- | --- | --- |
| Qwen4 | [`unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M`](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/tree/main) | [`unsloth/Qwen4-35B-A3B-MLX-4bit`](https://huggingface.co/unsloth/Qwen4-35B-A3B-MLX-4bit/tree/main) |
| Qwen3.6 35B-A3B | [`unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M`](https://huggingface.co/unsloth/Qwen3.6-35B-A3B-GGUF/tree/main) | [`unsloth/Qwen3.6-35B-A3B-MLX-4bit`](https://huggingface.co/unsloth/Qwen3.6-35B-A3B-MLX-4bit/tree/main) |
| Inkling 2 Mini | [`unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M`](https://huggingface.co/unsloth/Inkling-2-Mini-GGUF/tree/main) | [`unsloth/Inkling-2-Mini-MLX-4bit`](https://huggingface.co/unsloth/Inkling-2-Mini-MLX-4bit/tree/main) |
| Tiny Model | [`test/Tiny-GGUF:Q4`](https://huggingface.co/test/Tiny-GGUF/tree/main) | [`test/Tiny-MLX-4bit`](https://huggingface.co/test/Tiny-MLX-4bit/tree/main) |
| Qwen4 Alt | [`unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M`](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/tree/main) | [`unsloth/Qwen4-35B-A3B-MLX-4bit`](https://huggingface.co/unsloth/Qwen4-35B-A3B-MLX-4bit/tree/main) |

Use `--model OWNER/REPO:VARIANT` to select a GGUF variant.

## Other Section

Ця секція НЕ має потрапити у каталог (межа секцій "## Models"):

| Model | GGUF example |
| --- | --- |
| Should Not Appear | [`no/nope-GGUF:x`](https://huggingface.co/no/nope/tree/main) |