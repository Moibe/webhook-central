# syntax=docker/dockerfile:1
# Imagen de GestorDataAdminCoopel (Laravel 13 + Inertia/Vue). Vive aquí y no en el repo de la app, que es de Daniel (Exodya04).
# El contexto de build es el checkout de la app; ver compose.yml.

FROM php:8.4-apache AS php
RUN docker-php-ext-install -j"$(nproc)" pdo_mysql opcache && a2enmod rewrite

FROM php AS vendor
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends unzip git >/dev/null
COPY --from=composer:2 /usr/bin/composer /usr/local/bin/composer
WORKDIR /app
COPY composer.json composer.lock ./
RUN COMPOSER_ALLOW_SUPERUSER=1 composer install --no-dev --no-scripts --no-autoloader --prefer-dist --no-interaction --no-progress
COPY . .
RUN mkdir -p bootstrap/cache storage/framework/views storage/framework/cache storage/framework/sessions storage/logs \
 && COMPOSER_ALLOW_SUPERUSER=1 composer dump-autoload --no-dev --optimize --no-interaction \
 && chmod -R a+rX .

# El front importa Ziggy desde vendor/ y Tailwind lee vistas de vendor/: por eso va después de composer
FROM node:22-slim AS front
WORKDIR /app
COPY package.json package-lock.json .npmrc ./
RUN npm ci --no-audit --no-fund
COPY --from=vendor /app ./
RUN npm run build

FROM php
# La app acepta archivos de hasta 10 MB; con los límites de fábrica de PHP (2 MB / 8 MB) una foto normal fallaría
COPY <<'INI' /usr/local/etc/php/conf.d/zz-gestor-coopel.ini
upload_max_filesize = 12M
post_max_size = 14M
memory_limit = 256M
max_execution_time = 180
expose_php = Off
opcache.validate_timestamps = 0
INI
COPY <<'CONF' /etc/apache2/sites-available/000-default.conf
ServerName localhost
ServerTokens Prod
<VirtualHost *:80>
    DocumentRoot /var/www/html/public
    <Directory /var/www/html/public>
        AllowOverride All
        Require all granted
    </Directory>
    ErrorLog ${APACHE_LOG_DIR}/error.log
    CustomLog ${APACHE_LOG_DIR}/access.log combined
</VirtualHost>
CONF
# La configuración se cachea al arrancar (no en el build) porque sale del .env de cada ambiente
COPY --chmod=755 <<'SH' /usr/local/bin/iniciar
#!/bin/sh
set -e
php artisan config:cache --quiet
php artisan route:cache --quiet
php artisan view:cache --quiet
chown -R www-data:www-data storage bootstrap/cache
exec "$@"
SH
WORKDIR /var/www/html
COPY --from=vendor /app ./
COPY --from=front /app/public/build ./public/build
HEALTHCHECK --interval=10s --timeout=5s --start-period=40s --retries=6 CMD curl -fsS -o /dev/null http://127.0.0.1/up || exit 1
ENTRYPOINT ["iniciar"]
CMD ["apache2-foreground"]
