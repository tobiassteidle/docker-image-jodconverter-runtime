ARG TARGET_BASE_IMAGE=debian:trixie
ARG JAVA_VERSION=21
# Minimum Temurin version, build fails below it (CVE-2026-114938 "Java4Shell").
# Fixed releases: 17.0.21.1, 21.0.13.1, 25.0.5.1 - adjust together with JAVA_VERSION.
ARG JAVA_MIN_VERSION=21.0.13.1

############ JRESOURCE ############
# The JDK is installed from the Adoptium apt repository on the same base as the final image.
# The official eclipse-temurin Docker images lag behind security releases (no 21.0.13.1 tag yet),
# the apt repository provides them right away.
FROM $TARGET_BASE_IMAGE as jresource
ARG JAVA_VERSION
ARG JAVA_MIN_VERSION
ENV JAVA_MODULES=java.base,java.compiler,java.datatransfer,java.desktop,java.instrument,java.logging,java.management,java.management.rmi,java.naming,java.net.http,java.prefs,java.rmi,java.scripting,java.se,java.security.jgss,java.security.sasl,java.smartcardio,java.sql,java.sql.rowset,java.transaction.xa,java.xml,java.xml.crypto,jdk.accessibility,jdk.charsets,jdk.crypto.cryptoki,jdk.crypto.ec,jdk.dynalink,jdk.httpserver,jdk.incubator.vector,jdk.internal.vm.ci,jdk.internal.vm.compiler,jdk.internal.vm.compiler.management,jdk.jdwp.agent,jdk.jfr,jdk.jsobject,jdk.localedata,jdk.management,jdk.management.agent,jdk.management.jfr,jdk.naming.dns,jdk.naming.rmi,jdk.net,jdk.nio.mapmode,jdk.sctp,jdk.security.auth,jdk.security.jgss,jdk.unsupported,jdk.xml.dom,jdk.zipfs

# "set -eux" prints every command and stops at the first failing one, so the failing step is visible in the build log
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends wget ca-certificates apt-transport-https binutils; \
    mkdir -p /etc/apt/keyrings; \
    wget -O /etc/apt/keyrings/adoptium.asc https://packages.adoptium.net/artifactory/api/gpg/key/public; \
    echo "deb [signed-by=/etc/apt/keyrings/adoptium.asc] https://packages.adoptium.net/artifactory/deb $(awk -F= '/^VERSION_CODENAME/{print $2}' /etc/os-release) main" > /etc/apt/sources.list.d/adoptium.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends temurin-${JAVA_VERSION}-jdk; \
    JAVA_HOME_SRC="$(ls -d /usr/lib/jvm/temurin-${JAVA_VERSION}-jdk-* | head -n 1)"; \
    ln -s "$JAVA_HOME_SRC" /opt/jdk-src; \
    /opt/jdk-src/bin/java -version; \
    # --- CVE-2026-114938: fail the build if the installed Temurin is older than the fixed release ---
    JAVA_INSTALLED="$(/opt/jdk-src/bin/java -version 2>&1 | sed -n 's/.*version "\([0-9.]*\).*/\1/p' | head -n 1)"; \
    test -n "$JAVA_INSTALLED"; \
    dpkg --compare-versions "$JAVA_INSTALLED" ge "$JAVA_MIN_VERSION" \
      || { echo "Temurin $JAVA_INSTALLED is older than $JAVA_MIN_VERSION (CVE-2026-114938)"; exit 1; }; \
    /opt/jdk-src/bin/jlink \
       --add-modules $JAVA_MODULES \
       --strip-debug \
       --no-man-pages \
       --no-header-files \
       --compress=2 \
       --output /jre; \
    rm -rf /var/lib/apt/lists/*

############ JRE ############
ARG TARGET_BASE_IMAGE

FROM $TARGET_BASE_IMAGE as jre

ARG JAVA_VERSION

ENV JAVA_HOME=/opt/java/openjdk
ENV PATH "${JAVA_HOME}/bin:${PATH}"

# expose our GOSU user
ENV NONPRIVUSER=jodconverter
ENV NONPRIVGROUP=jodconverter

# Set default characterset encoding to UTF-8
ENV LANG=C.UTF-8
ENV LC_ALL=C.UTF-8

COPY --from=jresource /jre $JAVA_HOME

# using backports for libreoffice 26.x (trixie has 25.x)
RUN echo 'deb http://deb.debian.org/debian trixie-backports main' > /etc/apt/sources.list.d/backports.list \
  # upgrade packages of the base layer too, otherwise security fixes (e.g. libbrotli1) are never picked up
  && apt-get update && apt-get -y upgrade && apt-get -y install --no-install-recommends \
  locales-all libpng16-16t64 libxinerama1 libgl1 libfontconfig1 libfreetype6 libxrender1 \
  libxcb-shm0 libxcb-render0 adduser cpio findutils gosu fontconfig \
  # procps needed for us finding the libreoffice process, see https://github.com/sbraconnier/jodconverter/issues/127#issuecomment-463668183
  procps \
  fonts-crosextra-caladea fonts-crosextra-carlito fonts-dejavu fonts-liberation fonts-liberation-sans-narrow \
  fonts-linuxlibertine fonts-noto-core fonts-noto-extra fonts-noto-mono fonts-noto-ui-core fonts-sil-gentium-basic \
  # using backports for libreoffice 26.x (trixie has 25.x)
  && apt-get -y install --no-install-recommends -t trixie-backports \
    libreoffice-core libreoffice-common libreoffice-writer libreoffice-calc libreoffice-impress libreoffice-draw libreoffice-math \
  && apt-get autoremove -y \
  && apt-get clean \
  # --- CVE-2026-111497: libbrotli1 (loaded by soffice.bin) must be >= 1.1.0-2+deb13u1, fail the build otherwise ---
  && BROTLI_VERSION="$(dpkg-query -W -f='${Version}' libbrotli1)" \
  && { dpkg --compare-versions "$BROTLI_VERSION" ge 1.1.0-2+deb13u1 \
       || { echo "libbrotli1 $BROTLI_VERSION is vulnerable (CVE-2026-111497)"; exit 1; }; } \
  && UNWANTED="$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' \
       | awk '$1 == "ii" && $2 ~ /^(libavcodec|libavformat|libavfilter|libavutil|libpostproc|libswscale|libswresample|gstreamer1\.0-|libmagick|imagemagick|libopenexr|libmbedcrypto|firebird|libhsqldb|libbc.*-java)/ { print $2 }')" \
  && { [ -z "$UNWANTED" ] || { echo "unwanted packages installed: $UNWANTED"; exit 1; }; } \
  && groupadd $NONPRIVGROUP \
  && useradd -m $NONPRIVUSER -g $NONPRIVGROUP \
  && rm -rf /var/lib/apt/lists/*

# create font-cache for our gosu user
USER jodconverter
RUN fc-cache -fr
USER root

# We do not need a CMD nor ENTRYPOINT, since we are not going to run anything. This is just the libreoffice runtime for \
# running jodconverter - the app is packaged in a different repo

############ jdk ############

FROM jre as jdk
ARG JAVA_VERSION

# unset old JAVA_HOME (matches JRE) since we use a JDK here
ENV JAVA_HOME ""

# see https://adoptium.net/installation/linux/
RUN unset JAVA_HOME \
    && apt update && apt install -y wget apt-transport-https \
    && mkdir -p /etc/apt/keyrings \
    && wget -O - https://packages.adoptium.net/artifactory/api/gpg/key/public | tee /etc/apt/keyrings/adoptium.asc \
    && echo "deb [signed-by=/etc/apt/keyrings/adoptium.asc] https://packages.adoptium.net/artifactory/deb $(awk -F= '/^VERSION_CODENAME/{print$2}' /etc/os-release) main" | tee /etc/apt/sources.list.d/adoptium.list \
    && apt update \
    && apt install -y temurin-${JAVA_VERSION}-jdk \
    && apt autoclean -y && apt clean -y \
    # rm jdk
    && rm -fr /opt/java/openjdk

