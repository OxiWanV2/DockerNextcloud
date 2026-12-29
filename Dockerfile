FROM alpine:3.25

LABEL org.opencontainers.image.title="Nextcloud pour Pterodactyl" \
      org.opencontainers.image.description="Nextcloud (PHP-FPM + Nginx) sans privilèges, compatible Wings" \
      org.opencontainers.image.source="https://github.com/OxiWanV2/DockerNextcloud" \
      org.opencontainers.image.vendor="AzurHOSTS"

RUN apk upgrade --no-cache \
    && apk add --no-cache \
        bash \
        ca-certificates \
        curl \
        icu-data-full \
        libeatmydata \
        nginx \
        tzdata \
        imagemagick \
        imagemagick-heic \
        imagemagick-jpeg \
        imagemagick-svg \
        imagemagick-tiff \
        imagemagick-webp \
        php84 \
        php84-fpm \
        php84-bcmath \
        php84-bz2 \
        php84-ctype \
        php84-curl \
        php84-dom \
        php84-exif \
        php84-fileinfo \
        php84-gd \
        php84-gmp \
        php84-iconv \
        php84-intl \
        php84-mbstring \
        php84-opcache \
        php84-openssl \
        php84-pcntl \
        php84-pdo \
        php84-pdo_mysql \
        php84-pdo_pgsql \
        php84-pdo_sqlite \
        php84-pecl-apcu \
        php84-pecl-imagick \
        php84-posix \
        php84-session \
        php84-simplexml \
        php84-sodium \
        php84-sysvsem \
        php84-xml \
        php84-xmlreader \
        php84-xmlwriter \
        php84-zip \
    && ln -sf /usr/bin/php84 /usr/bin/php \
    && adduser -D -u 1000 -h /home/container -s /bin/bash container

COPY conf/php.ini /etc/php84/conf.d/99-nextcloud.ini
COPY conf/nginx.conf conf/php-fpm.conf conf/system-config.php /opt/nextcloud/
COPY entrypoint.sh /entrypoint.sh

# Un fichier enregistré en CRLF (Windows) empêcherait le conteneur de démarrer.
RUN sed -i 's/\r$//' /entrypoint.sh /opt/nextcloud/* /etc/php84/conf.d/99-nextcloud.ini \
    && chmod 0755 /entrypoint.sh \
    && chmod 0644 /opt/nextcloud/* /etc/php84/conf.d/99-nextcloud.ini

USER container
ENV USER=container HOME=/home/container
WORKDIR /home/container

STOPSIGNAL SIGTERM
CMD ["/bin/bash", "/entrypoint.sh"]
