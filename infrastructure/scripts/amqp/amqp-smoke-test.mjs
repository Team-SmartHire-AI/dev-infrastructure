import { randomUUID } from 'node:crypto';
import amqp from 'amqplib';

function getRequiredEnv(name) {
  const value = process.env[name];
  if (!value) {
    throw new Error(`Missing required environment variable: ${name}`);
  }
  return value;
}

function withTimeout(promise, timeoutMs, label) {
  let timerId;
  const timeoutPromise = new Promise((_, reject) => {
    timerId = setTimeout(() => {
      reject(new Error(`Timed out after ${timeoutMs}ms while ${label}`));
    }, timeoutMs);
  });

  return Promise.race([promise, timeoutPromise]).finally(() => {
    if (timerId) {
      clearTimeout(timerId);
    }
  });
}

async function safeClose(channel, connection, timeoutMs) {
  if (channel) {
    try {
      await withTimeout(channel.close(), Math.min(timeoutMs, 2000), 'closing AMQP channel');
    } catch {
      // Channel may already be closed after a broker-initiated error (e.g. 403 ACCESS_REFUSED)
    }
  }
  if (connection) {
    try {
      await withTimeout(connection.close(), Math.min(timeoutMs, 2000), 'closing AMQP connection');
    } catch {
      // Connection may already be closed
    }
  }
}

async function runFullSmokeTest(channel, timeoutMs, suffix) {
  const exchangeName = `smarthire.smoke.ex.${suffix}`;
  const queueName = `smarthire.smoke.q.${suffix}`;
  const routingKey = `smoke.key.${suffix}`;
  const testId = randomUUID();
  const payloadObject = {
    event: 'smarthire.infra.smoke_test',
    testId,
    timestamp: new Date().toISOString(),
  };
  const payloadBuffer = Buffer.from(JSON.stringify(payloadObject), 'utf8');

  let consumerTag = '';

  try {
    await withTimeout(
      channel.assertExchange(exchangeName, 'direct', { durable: false, autoDelete: true }),
      timeoutMs,
      'declaring temporary exchange',
    );
    await withTimeout(
      channel.assertQueue(queueName, { durable: false, exclusive: false, autoDelete: true }),
      timeoutMs,
      'declaring temporary queue',
    );
    await withTimeout(
      channel.bindQueue(queueName, exchangeName, routingKey),
      timeoutMs,
      'binding temporary queue to exchange',
    );

    const consumedPromise = new Promise((resolve, reject) => {
      const onChannelError = (err) => {
        reject(err instanceof Error ? err : new Error(String(err)));
      };
      const onChannelClose = () => {
        reject(new Error('AMQP channel closed before smoke message was consumed'));
      };
      channel.once('error', onChannelError);
      channel.once('close', onChannelClose);

      channel
        .consume(
          queueName,
          (msg) => {
            if (!msg) {
              channel.off('error', onChannelError);
              channel.off('close', onChannelClose);
              reject(new Error('Consumer cancelled by RabbitMQ before receiving smoke message'));
              return;
            }
            try {
              const parsed = JSON.parse(msg.content.toString('utf8'));
              if (parsed.testId !== testId) {
                channel.nack(msg, false, false);
                channel.off('error', onChannelError);
                channel.off('close', onChannelClose);
                reject(new Error('Consumed message testId did not match published testId'));
                return;
              }
              channel.ack(msg);
              channel.off('error', onChannelError);
              channel.off('close', onChannelClose);
              resolve(parsed);
            } catch (err) {
              channel.nack(msg, false, false);
              channel.off('error', onChannelError);
              channel.off('close', onChannelClose);
              reject(err);
            }
          },
          { noAck: false },
        )
        .then((ok) => {
          consumerTag = ok.consumerTag;
        })
        .catch((err) => {
          channel.off('error', onChannelError);
          channel.off('close', onChannelClose);
          reject(err);
        });
    });

    const published = channel.publish(exchangeName, routingKey, payloadBuffer, {
      contentType: 'application/json',
      persistent: false,
      messageId: testId,
    });
    if (!published) {
      throw new Error('AMQP channel write buffer saturated while publishing smoke message');
    }

    await withTimeout(channel.waitForConfirms(), timeoutMs, 'waiting for publisher confirm');
    await withTimeout(consumedPromise, timeoutMs, 'consuming and acknowledging smoke message');
  } finally {
    if (consumerTag) {
      try {
        await withTimeout(
          channel.cancel(consumerTag),
          Math.min(timeoutMs, 2000),
          'cancelling AMQP consumer',
        );
      } catch {
        // Best-effort consumer cleanup
      }
    }
    try {
      await withTimeout(
        channel.deleteQueue(queueName),
        Math.min(timeoutMs, 2000),
        'deleting temporary queue',
      );
    } catch {
      // Queue is autoDelete or already deleted
    }
    try {
      await withTimeout(
        channel.deleteExchange(exchangeName),
        Math.min(timeoutMs, 2000),
        'deleting temporary exchange',
      );
    } catch {
      // Exchange is autoDelete or already deleted
    }
  }
}

async function runPublishExisting(channel, timeoutMs) {
  const exchangeName = process.env['AMQP_EXCHANGE'] ?? '';
  const routingKey = getRequiredEnv('AMQP_ROUTING_KEY');
  const payload = Buffer.from(JSON.stringify({ testId: randomUUID() }), 'utf8');

  channel.publish(exchangeName, routingKey, payload, { contentType: 'application/json' });
  await withTimeout(channel.waitForConfirms(), timeoutMs, 'waiting for publisher confirm');
}

async function runConsumeExisting(channel, timeoutMs) {
  const queueName = getRequiredEnv('AMQP_QUEUE');
  let consumerTag = '';

  try {
    const ok = await withTimeout(
      channel.consume(queueName, () => {}, { noAck: false }),
      timeoutMs,
      'starting consumer on existing queue',
    );
    consumerTag = ok.consumerTag;
  } finally {
    if (consumerTag) {
      try {
        await withTimeout(
          channel.cancel(consumerTag),
          Math.min(timeoutMs, 2000),
          'cancelling consumer',
        );
      } catch {
        // Best-effort cleanup
      }
    }
  }
}

async function main() {
  const hostname = process.env['AMQP_HOST'] || '127.0.0.1';
  const port = Number.parseInt(process.env['AMQP_PORT'] || '5672', 10);
  const vhost = process.env['AMQP_VHOST'] || '/';
  const username = getRequiredEnv('AMQP_USER');
  const password = getRequiredEnv('AMQP_PASS');
  const timeoutMs = Number.parseInt(process.env['AMQP_TIMEOUT_MS'] || '5000', 10);
  const mode = process.env['AMQP_MODE'] || 'full';

  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error(`Invalid AMQP_PORT: ${process.env['AMQP_PORT']}`);
  }
  if (!Number.isInteger(timeoutMs) || timeoutMs < 100) {
    throw new Error(`Invalid AMQP_TIMEOUT_MS: ${process.env['AMQP_TIMEOUT_MS']}`);
  }

  let connection;
  let channel;

  try {
    connection = await withTimeout(
      amqp.connect(
        {
          protocol: 'amqp',
          hostname,
          port,
          username,
          password,
          vhost,
        },
        { timeout: timeoutMs },
      ),
      timeoutMs,
      `connecting to RabbitMQ AMQP at ${hostname}:${port}`,
    );
    connection.on('error', () => {
      // Prevent unhandled error crashes during negative permission/disconnect tests
    });

    if (mode === 'consume-existing') {
      channel = await withTimeout(connection.createChannel(), timeoutMs, 'creating AMQP channel');
    } else {
      channel = await withTimeout(
        connection.createConfirmChannel(),
        timeoutMs,
        'creating AMQP confirm channel',
      );
    }
    let lastChannelError = null;
    channel.on('error', (err) => {
      lastChannelError = err instanceof Error ? err : new Error(String(err));
    });

    try {
      if (mode === 'full') {
        const suffix = `${process.pid}-${Date.now()}`;
        await runFullSmokeTest(channel, timeoutMs, suffix);
      } else if (mode === 'publish-existing') {
        await runPublishExisting(channel, timeoutMs);
      } else if (mode === 'consume-existing') {
        await runConsumeExisting(channel, timeoutMs);
      } else {
        throw new Error(`Unsupported AMQP_MODE: ${mode}`);
      }
    } catch (err) {
      if (lastChannelError) {
        throw lastChannelError;
      }
      throw err;
    }
  } finally {
    await safeClose(channel, connection, timeoutMs);
  }
}

main().catch((err) => {
  const message = err instanceof Error ? err.message : String(err);
  console.error(`[AMQP-SMOKE-ERROR] ${message}`);
  process.exit(1);
});
