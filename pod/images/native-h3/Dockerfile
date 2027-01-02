# syntax=docker/dockerfile:1.19
# Use the screened artifacts, including the pinned tokenizer and DeCo objects.
# The caller passes the repository root as the build context named source.
# Only the final COPY stages ship. Deleting files on top of the old image
# would still download and unpack every byte.
FROM ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit@sha256:907a6bbe783d320e5cb45c04c6badb3a6980db33eda6198d4a71f1abcaca3d99 AS split
FROM ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit@sha256:83bcf390b319dd7888fb1fc5dd05c42b99f52d572b8940804d6676c50feddddf AS standalone

FROM split AS trimmed
WORKDIR /
RUN set -eu; \
    rm -rf /opt/ComfyUI /opt/comfyui-baked /opt/render /opt/render-venv /usr/local/share/jupyter /tmp/h3-int8-backend-wheel-cache; \
    cd /usr/local/lib/python3.12/dist-packages; \
    rm -rf comfy* OpenGL* PyOpenGL* av av.libs av-*.dist-info \
        jupyter* notebook* ipykernel* IPython ipython* cv2 opencv_python* \
        transformers transformers-*.dist-info tokenizers tokenizers-*.dist-info \
        huggingface_hub huggingface_hub-*.dist-info safetensors safetensors-*.dist-info; \
    find . -type d -name __pycache__ -prune -exec rm -rf '{}' +

FROM scratch AS runtime
COPY --from=trimmed --exclude=opt/native --exclude=usr/local/lib/python3.12 / /
COPY --from=trimmed /usr/local/lib/python3.12/ /usr/local/lib/python3.12/
ENV PATH=/usr/local/cuda/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    LD_LIBRARY_PATH=/usr/local/cuda/lib64 NVIDIA_VISIBLE_DEVICES=all NVIDIA_DRIVER_CAPABILITIES=all \
    NVIDIA_DISABLE_REQUIRE=true PYTHONUNBUFFERED=1 HF_HUB_DISABLE_TELEMETRY=1 \
    PYTHONPATH=/opt/native:/opt/native/deps:/opt/native/deps/nvidia_cutlass_dsl/dsl_packages:/opt/worker/lib/python3.12/site-packages \
    HF_HUB_OFFLINE=1 OMP_NUM_THREADS=2 CUTE_DSL_ARCH=sm_120a PYTORCH_ALLOC_CONF=expandable_segments:True \
    FLASHINFER_DISABLE_JIT=1 FLASHINFER_CUDA_ARCH_LIST=12.0a TVM_FFI_DISABLE_TORCH_C_DLPACK=1
WORKDIR /opt/native
ENTRYPOINT ["/usr/bin/python3.12", "-m", "pod.render.h3_serverless"]

FROM runtime AS encoder
ENV H3_ROLE=encoder
# The Ada encoder uses Torch Flash. Only Blackwell executes the DeCo exports.
COPY --from=split --exclude=deco* --exclude=*.o --exclude=deps/nvidia_cutlass_dsl* \
    --exclude=deps/tvm_ffi* --exclude=deps/apache_tvm_ffi* /opt/native/ ./
RUN --network=none --mount=type=bind,source=check.py,target=/check.py python3.12 -B /check.py

FROM runtime AS renderer
ENV H3_ROLE=renderer
COPY --from=split /opt/native/ ./
# This checkout's worker code replaces the copies inside the screened images.
COPY --from=source pod/render/h3_*.py pod/render/native_h3.py pod/render/singularity.py \
    pod/render/h3_int8_weights.json ./pod/render/
COPY --from=source pod/scripts/render_serverless.py ./pod/scripts/
COPY --from=source app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json \
    ./app/Sources/ConceptStudio/Resources/Cockpit/
RUN --network=none --mount=type=bind,source=check.py,target=/check.py python3.12 -B /check.py

FROM runtime AS combined
ENV H3_ROLE=combined
COPY --from=standalone /opt/native/ ./
COPY --from=source pod/render/h3_*.py pod/render/native_h3.py pod/render/singularity.py \
    pod/render/h3_int8_weights.json ./pod/render/
COPY --from=source pod/scripts/render_serverless.py ./pod/scripts/
COPY --from=source app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json \
    ./app/Sources/ConceptStudio/Resources/Cockpit/
RUN --network=none --mount=type=bind,source=check.py,target=/check.py python3.12 -B /check.py
