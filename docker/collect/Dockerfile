# Collection container (data rules S7 4.2, 3-1): fetches one source into _staging and nothing else.
# No LLM CLI, no git, no multiagents code: the build context is docker/collect only. Python's
# standard library is all a collection script gets (urllib, csv, zipfile, json ...).
FROM python:3.12-alpine

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    HOME=/tmp

RUN adduser -D -H -u 10001 collector \
 && mkdir -p /opt/collect /collector /staging

COPY entrypoint.py collectlib.py /opt/collect/

USER 10001:10001
WORKDIR /tmp
ENTRYPOINT ["python", "-I", "/opt/collect/entrypoint.py"]
