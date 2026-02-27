FROM archlinux:latest

# Install essential tools and set up a fast mirror
RUN pacman -Syu --noconfirm && \
    pacman -S --noconfirm reflector && \
    # Use reflector to pick a fast mirror (or set a known good one manually)
    reflector --latest 10 --protocol https --sort rate --save /etc/pacman.d/mirrorlist && \
    pacman -S --noconfirm sudo git base-devel fakeroot which

# Create non‑root user with passwordless sudo
RUN useradd -m -G wheel builder && \
    echo "builder ALL=(ALL) NOPASSWD: ALL" >> /etc/sudoers.d/builder

# Set locale to avoid Perl warnings
RUN echo "en_US.UTF-8 UTF-8" > /etc/locale.gen && locale-gen
ENV LANG=en_US.UTF-8

# Pre‑create cache directory with correct ownership
RUN mkdir -p /home/builder/.cache && chown builder:builder /home/builder/.cache

# Copy the restore script
COPY system-restore.sh system-restore.conf /home/builder/
RUN chown builder:builder /home/builder/system-restore.sh && \
    chmod +x /home/builder/system-restore.sh

USER builder
WORKDIR /home/builder

CMD ["./system-restore.sh"]
