FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN apt-get update && apt-get install -y --no-install-recommends git openssh-client && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py .
EXPOSE 7000
CMD ["uvicorn", "app:app", "--host", "127.0.0.1", "--port", "7000", "--proxy-headers"]
