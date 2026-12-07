FROM python:3.12-slim
WORKDIR /mock
COPY mock.py /mock/mock.py
EXPOSE 8080
# The mock serves one box; one worker process is plenty and keeps the canned
# state (devices, sessions, traffic counters) in a single memory space.
CMD ["python3", "/mock/mock.py"]
