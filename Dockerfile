FROM archlinux:latest

# Minimal deps for script dry-run smoke testing.
RUN pacman -Syu --noconfirm && \
    pacman -S --noconfirm --needed bash sudo coreutils grep sed gawk git && \
    pacman -Scc --noconfirm

# Non-root user with passwordless sudo (script expects non-root + sudo).
RUN useradd -m -G wheel builder && \
    echo "builder ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/builder && \
    chmod 0440 /etc/sudoers.d/builder

# Avoid locale warnings in some tools.
RUN echo "en_US.UTF-8 UTF-8" > /etc/locale.gen && locale-gen
ENV LANG=en_US.UTF-8

WORKDIR /home/builder

# Copy canonical script + configs.
COPY --chown=builder:builder system-restore.sh system-restore.conf system-restore.machine.conf ./
RUN chmod +x ./system-restore.sh

USER builder

# Default: smoke-test script logic only (no real system changes).
CMD ["./system-restore.sh", "--dry-run", "--skip", "mirrors,services,groups_shell,settings,stow,build"]
