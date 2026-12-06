<?php

declare(strict_types=1);

namespace App\Shared\Console;

use Illuminate\Console\Command;
use Illuminate\Support\Facades\Artisan;
use JsonException;
use stdClass;
use Symfony\Component\Console\Output\BufferedOutput;

/**
 * `scramble:export`, але з читабельною кирилицею (known issue Дня 11, закрито на Дні 25).
 *
 * Scramble пише JSON без JSON_UNESCAPED_UNICODE: опис «Пошук квартир» у файлі стає `По…`,
 * і diff специфікації в PR нечитабельний — а саме він показує рев'юеру, що змінилось в API.
 * Обгортка бере специфікацію з `--stdout` і перекодовує. Декодуємо в об'єкти, а не в масиви:
 * інакше порожні `{}` (напр. `properties` без полів) стали б `[]` — інша схема, не просто інший формат.
 */
final class ExportOpenApi extends Command
{
    protected $signature = 'openapi:export {--path=docs/openapi.json : Куди записати специфікацію (відносно кореня проєкту)}';

    protected $description = 'Export the OpenAPI spec (Scramble) with unescaped Unicode for readable diffs';

    public function handle(): int
    {
        $buffer = new BufferedOutput;
        $exit = Artisan::call('scramble:export', ['--stdout' => true], $buffer);
        if ($exit !== self::SUCCESS) {
            $this->error('scramble:export failed.');

            return self::FAILURE;
        }

        try {
            $spec = json_decode($buffer->fetch(), false, flags: JSON_THROW_ON_ERROR);
            if (! $spec instanceof stdClass) {
                $this->error('scramble:export returned something other than a JSON object.');

                return self::FAILURE;
            }

            $json = json_encode($spec, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_THROW_ON_ERROR);
        } catch (JsonException $e) {
            $this->error("Invalid OpenAPI JSON from scramble:export: {$e->getMessage()}");

            return self::FAILURE;
        }

        $path = base_path($this->option('path') ?? 'docs/openapi.json');
        file_put_contents($path, $json."\n");
        $this->info("OpenAPI spec exported to {$path}.");

        return self::SUCCESS;
    }
}
