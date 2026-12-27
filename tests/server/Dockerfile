FROM debian:13-slim
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends openssh-server rsync python3 >/dev/null && mkdir -p /run/sshd && useradd -m -d /srv/nasbackup -s /bin/sh nasbackup && usermod -p '*' nasbackup && mkdir -p /srv/nasbackup/.ssh
CMD ["/usr/sbin/sshd","-D","-e"]
