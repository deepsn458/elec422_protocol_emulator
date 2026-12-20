FROM ubuntu:24.04
RUN apt-get update \
 && apt-get install -y --no-install-recommends irsim xvfb xauth \
 && rm -rf /var/lib/apt/lists/* \
 && ln -s "$(dpkg -L irsim | grep '/irsimexec$')" /usr/local/bin/irsimexec