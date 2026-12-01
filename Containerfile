# The multigr8 GUI: one SBCL executable and the files the browser loads.
FROM registry.fedoraproject.org/fedora:44 AS build
RUN dnf install -y --setopt=install_weak_deps=False sbcl git openssl-libs gcc && dnf clean all
WORKDIR /src
COPY scripts/ scripts/
RUN scripts/fetch-deps.sh
COPY multigr8.asd ./
COPY src/ src/
COPY static/ static/
RUN scripts/lisp --load scripts/build.lisp

FROM registry.fedoraproject.org/fedora-minimal:44
RUN microdnf install -y --setopt=install_weak_deps=0 openssl-libs ca-certificates kubernetes-client \
 && microdnf clean all
COPY --from=build /src/build/multigr8 /usr/bin/multigr8
COPY static/ /usr/share/multigr8/static/
ENV MULTIGR8_STATIC=/usr/share/multigr8/static/
USER 1001
EXPOSE 8080 8081
ENTRYPOINT ["/usr/bin/multigr8"]
CMD ["serve"]
