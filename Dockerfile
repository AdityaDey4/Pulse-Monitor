FROM node:22-slim
RUN apt-get update && apt-get install -y openssl ca-certificates && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY package*.json ./
RUN npm ci
COPY . .

# NEXT_PUBLIC_* values are baked in at build time
ARG NEXT_PUBLIC_APP_URL
ARG NEXT_PUBLIC_SOCKET_URL
ENV NEXT_PUBLIC_APP_URL=$NEXT_PUBLIC_APP_URL NEXT_PUBLIC_SOCKET_URL=$NEXT_PUBLIC_SOCKET_URL

# placeholder so prisma.config.ts and the build don't fail
ENV DATABASE_URL=postgresql://x:x@localhost:5432/x
# raise Node's heap limit for the build only (not persisted into the runtime image)
RUN npx prisma generate && NODE_OPTIONS=--max-old-space-size=1536 npm run build
CMD ["npm", "start"]
